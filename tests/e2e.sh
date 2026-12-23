#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
if [[ $# -gt 0 ]]; then
  binary=$1
  binary=$(cd "$(dirname "$binary")" && pwd)/$(basename "$binary")
else
  cargo build --manifest-path "$repo/Cargo.toml"
  binary="$repo/target/debug/yabane"
fi
work=$(mktemp -d)
available_port() {
  python3 -c 'import socket; sock = socket.socket(); sock.bind(("127.0.0.1", 0)); print(sock.getsockname()[1]); sock.close()'
}
port=${YABANE_E2E_PORT:-$(available_port)}
upstream_port=$(available_port)
while [[ $upstream_port == "$port" ]]; do upstream_port=$(available_port); done
pid=
upstream_pid=
# A failing run keeps its temporary data directory and logs when YABANE_E2E_KEEP=1,
# so the failure can be inspected without rerunning the whole suite.
cleanup() {
  status=$?
  [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
  [[ -n "$upstream_pid" ]] && kill "$upstream_pid" 2>/dev/null || true
  if [[ $status -ne 0 && ${YABANE_E2E_KEEP:-} == 1 ]]; then
    echo "E2E failed; keeping $work (YABANE_E2E_KEEP=1)" >&2
  else
    rm -rf "$work"
  fi
  return $status
}
trap cleanup EXIT
cd "$work"
# Activity is stored as one JSON Lines file per UTC day, so every count spans the
# files that are still retained instead of one flat history file.
activity_lines() { cat data/activity/*.jsonl 2>/dev/null | wc -l | tr -d ' '; }
version_output=$("$binary" --version)
[[ $version_output =~ ^yabane\ ([0-9a-f]{8}|unknown)\ \(.+\)$ ]]
[[ $("$binary" --help) == *"Initial Activity retention before a setting is saved"* ]]
[[ $("$binary" --help) == *"Provider total request deadline [default: 28800]"* ]]
[[ $("$binary" --help) == *"Shutdown grace before interrupting requests [default: 60]"* ]]
[[ $("$binary" --help) == *"--no-extensions"* ]]
if YABANE_ACTIVITY_RETENTION_DAYS=0 "$binary" --addr "127.0.0.1:$port" >invalid-retention.log 2>&1; then
  echo "invalid activity retention unexpectedly started" >&2; exit 1
fi
grep -q 'YABANE_ACTIVITY_RETENTION_DAYS must be between 1 and 3650' invalid-retention.log
if YABANE_UPSTREAM_READ_TIMEOUT_SECONDS=0 "$binary" --addr "127.0.0.1:$port" >invalid-upstream-timeout.log 2>&1; then
  echo "invalid upstream timeout unexpectedly started" >&2; exit 1
fi
grep -q 'YABANE_UPSTREAM_READ_TIMEOUT_SECONDS must be an integer between 1 and 86400' invalid-upstream-timeout.log
mkdir -p data
cat >data/providers.json <<'JSON'
[{"id":"subscription-fixture","name":"Subscription fixture","extra_headers":{},"extra_body":{},"defaults_endpoint_ids":[],"endpoints":[{"id":"chatgpt","api_type":"openai_codex","base_url":"https://chatgpt.com/backend-api","socks5_proxy":null,"extra_headers":{},"extra_body":{},"requires_credential":true,"credentials":[{"id":"account","name":"OpenAI account","weight":100,"enabled":true,"kind":"openai_subscription","access_token":"fixture","refresh_token":"fixture","expires_at":4102444800,"account_id":"fixture"},{"id":"account-2","name":"OpenAI account 2","weight":100,"enabled":true,"kind":"openai_subscription","access_token":"fixture-two","refresh_token":"fixture-two","expires_at":4102444800,"account_id":"fixture-two"}],"rate_limit_cooldown":{"seconds":0,"honor_retry_after":false}}],"discovered_models":[],"model_endpoints":{},"model_endpoint_preferences":[],"models_discovered_at":null,"model_discovery_error":null}]
JSON
# Simulate crashes after multi-file replacements but before their rollback
# journals were removed. Startup must restore each complete old file set before
# parsing either configuration or Activity.
python3 - <<'PY'
import datetime
import json
from pathlib import Path

path = Path('data/providers.json')
previous = path.read_bytes()
path.write_bytes(b'{interrupted')
Path('data/config-transaction.json').write_text(json.dumps({
    'version': 1,
    'entries': [{'path': str(path), 'previous': list(previous)}],
}))
settings_path = Path('data/activity-settings.json')
settings_path.write_text(json.dumps({'retention_days': 30}))
activity_directory = Path('data/activity')
activity_directory.mkdir(parents=True, exist_ok=True)
day = datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%d')
day_path = activity_directory / f'{day}.jsonl'
day_path.write_bytes(b'')
day_previous = day_path.read_bytes()
day_path.write_bytes(b'{interrupted')
Path('data/activity-transaction.json').write_text(json.dumps({
    'version': 1,
    'entries': [{'path': str(day_path), 'previous': list(day_previous)}],
}))
PY
TURNSTILE_SECRET="${TURNSTILE_TEST_SECRET:-1x0000000000000000000000000000000AA}" \
YABANE_UPSTREAM_CONNECT_TIMEOUT_SECONDS=1 \
YABANE_UPSTREAM_READ_TIMEOUT_SECONDS=1 \
YABANE_UPSTREAM_TOTAL_TIMEOUT_SECONDS=3 \
"$binary" --addr "127.0.0.1:$port" >server.log 2>&1 & pid=$!
ready=false
for _ in $(seq 1 50); do
  if curl -sf "http://127.0.0.1:$port/healthz" >/dev/null; then ready=true; break; fi
  if ! kill -0 "$pid" 2>/dev/null; then cat server.log >&2; echo "Yabane exited before becoming ready" >&2; exit 1; fi
  sleep .1
done
if [[ $ready != true ]]; then cat server.log >&2; echo "Yabane did not become ready" >&2; exit 1; fi
[[ ! -e data/config-transaction.json ]]
[[ ! -e data/activity-transaction.json ]]
[[ ! -s data/activity/"$(date -u +%F)".jsonl ]]
[[ $(jq -r '.retention_days' data/activity-settings.json) == 30 ]]
[[ $(jq -r '.[0].id' data/providers.json) == subscription-fixture ]]
# A policy stored in the earlier shape is read without rewriting the file the
# administrator has, and reads back as the source it always meant.
[[ $(jq -r '.[0].endpoints[0].rate_limit_cooldown.honor_retry_after' data/providers.json) == false ]]
base="http://127.0.0.1:$port"
cookie="$work/cookie.txt"
about=$(curl -fsS "$base/about")
[[ $(printf '%s' "$about" | jq -r .name) == yabane ]]
[[ $(printf '%s' "$about" | jq -r 'has("version")') == false ]]
[[ $(printf '%s' "$about" | jq -r .commit) =~ ^([0-9a-f]{8}|unknown)$ ]]
[[ $(printf '%s' "$about" | jq -r .commit_time) =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}T.*|unknown)$ ]]
[[ $(printf '%s' "$about" | jq -r .license) == MIT ]]
[[ $(printf '%s' "$about" | jq -r .license_text) == "MIT License"* ]]
turnstile_config=$(curl -fsS "$base/admin/turnstile-config")
[[ $(printf '%s' "$turnstile_config" | jq -r .enabled) == true ]]
[[ $(printf '%s' "$turnstile_config" | jq -r .site_key) == 1x00000000000000000000AA ]]
setup_payload='{"username":"admin","email":"admin@example.com","password":"password123"}'
curl -sS -c "$work/cookie-one.txt" -o "$work/setup-one.json" -w '%{http_code}' -X POST "$base/admin/setup" -H 'content-type: application/json' -d "$setup_payload" >"$work/setup-one.status" & setup_one_pid=$!
curl -sS -c "$work/cookie-two.txt" -o "$work/setup-two.json" -w '%{http_code}' -X POST "$base/admin/setup" -H 'content-type: application/json' -d "$setup_payload" >"$work/setup-two.status" & setup_two_pid=$!
wait "$setup_one_pid" "$setup_two_pid"
[[ $(sort "$work/setup-one.status" "$work/setup-two.status" | paste -sd, -) == 204,409 ]]
if [[ $(<"$work/setup-one.status") == 204 ]]; then cp "$work/cookie-one.txt" "$cookie"; else cp "$work/cookie-two.txt" "$cookie"; fi
[[ $(curl -sS -o /dev/null -w '%{http_code}' -X POST "$base/admin/setup" -H 'content-type: application/json' -d '{"username":"other","email":"other@example.com","password":"password456"}') == 409 ]]
cat >upstream.py <<'PY'
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import sys
import time

class Handler(BaseHTTPRequestHandler):
    posts = 0
    def do_GET(self):
        if self.path == '/count':
            body = str(Handler.posts).encode()
            self.send_response(200); self.send_header('content-type', 'text/plain'); self.end_headers(); self.wfile.write(body); return
        endpoint = self.headers.get('authorization', 'Bearer unknown').removeprefix('Bearer ')
        if self.path not in ['/v1/models', '/nested/v1/models', '/v2/models']:
            self.send_response(404); self.end_headers(); return
        models = {'one': ['model-a', 'shared'], 'two': ['model-b', 'shared'], 'nested': ['nested-model'], 'namespaced': ['google/gemma-3-27b-it', 'plain-model'], 'versioned': ['versioned-model']}.get(endpoint, [])
        if self.path == '/nested/v1/models' and endpoint != 'nested':
            models = []
        # A Provider that versions its API itself serves the same catalog at its
        # own root, never below a repeated `/v1`.
        if self.path == '/v2/models' and endpoint != 'versioned':
            models = []
        body = json.dumps({'object': 'list', 'data': [{'id': model} for model in models]}).encode()
        self.send_response(200); self.send_header('content-type', 'application/json'); self.end_headers(); self.wfile.write(body)
    def do_POST(self):
        Handler.posts += 1
        length = int(self.headers.get('content-length', 0)); request = json.loads(self.rfile.read(length))
        endpoint = self.headers.get('authorization', '').removeprefix('Bearer ') or self.headers.get('x-api-key', 'unknown')
        if endpoint in ('throttled', 'throttled-silent'):
            body = json.dumps({'error': {'message': 'quota exhausted', 'type': 'rate_limit_error'}}).encode()
            self.send_response(429); self.send_header('content-type', 'application/json')
            if endpoint == 'throttled':
                self.send_header('retry-after', '120')
            self.end_headers(); self.wfile.write(body); return
        if request.get('model') == 'timeout-before-headers':
            time.sleep(2)
            try:
                self.send_response(200); self.send_header('content-type', 'application/json'); self.end_headers(); self.wfile.write(b'{}')
            except BrokenPipeError:
                pass
            return
        if request.get('model') == 'timeout-idle-stream':
            self.send_response(200); self.send_header('content-type', 'text/event-stream'); self.end_headers(); self.wfile.flush()
            time.sleep(2)
            try:
                self.wfile.write(b'data: [DONE]\\n\\n')
            except BrokenPipeError:
                pass
            return
        if request.get('model') == 'timeout-keepalive-stream':
            self.send_response(200); self.send_header('content-type', 'text/event-stream'); self.end_headers()
            try:
                for _ in range(16):
                    self.wfile.write(b': keepalive\\n\\n'); self.wfile.flush(); time.sleep(0.25)
            except BrokenPipeError:
                pass
            return
        if self.path == '/v1/messages':
            if self.headers.get('openai-organization') or self.headers.get('openai-project') or self.headers.get('anthropic-version') != '2023-06-01' or self.headers.get('accept-encoding') != 'identity':
                self.send_response(400); self.end_headers(); return
            if not isinstance(request.get('messages'), list) or 'max_tokens' not in request:
                self.send_response(400); self.end_headers(); return
            if request.get('stream'):
                frames = [
                    ('message_start', {'type': 'message_start', 'message': {'id': 'msg-converted', 'type': 'message', 'role': 'assistant', 'model': request['model'], 'content': [], 'usage': {'input_tokens': 7, 'output_tokens': 0}}}),
                    ('content_block_start', {'type': 'content_block_start', 'index': 0, 'content_block': {'type': 'text', 'text': ''}}),
                    ('content_block_delta', {'type': 'content_block_delta', 'index': 0, 'delta': {'type': 'text_delta', 'text': 'from-anthropic-stream'}}),
                    ('content_block_stop', {'type': 'content_block_stop', 'index': 0}),
                    ('message_delta', {'type': 'message_delta', 'delta': {'stop_reason': 'end_turn', 'stop_sequence': None}, 'usage': {'output_tokens': 2}}),
                    ('message_stop', {'type': 'message_stop'}),
                ]
                body = ''.join(f'event: {event}\ndata: {json.dumps(data)}\n\n' for event, data in frames).encode()
                self.send_response(200); self.send_header('content-type', 'text/event-stream'); self.end_headers(); self.wfile.write(body); return
            body = json.dumps({'id': 'msg-converted', 'type': 'message', 'role': 'assistant', 'model': request['model'], 'content': [{'type': 'text', 'text': 'from-anthropic'}], 'stop_reason': 'end_turn', 'stop_sequence': None, 'usage': {'input_tokens': 7, 'output_tokens': 2}}).encode()
            self.send_response(200); self.send_header('content-type', 'application/json'); self.send_header('etag', '"anthropic-body"'); self.send_header('digest', 'sha-256=upstream'); self.end_headers(); self.wfile.write(body); return
        if endpoint == 'responses-stream':
            bad_format = request.get('text', {}).get('format', {}).get('type') == 'json_schema' and 'json_schema' in request.get('text', {}).get('format', {})
            bad_choice = isinstance(request.get('tool_choice'), dict) and request['tool_choice'].get('type') == 'function' and 'function' in request['tool_choice']
            if self.path != '/v1/responses' or not isinstance(request.get('input'), list) or 'max_tokens' in request or 'frequency_penalty' in request or bad_format or bad_choice:
                self.send_response(400); self.end_headers(); return
            if request.get('model') == 'gpt-document' and request.get('input', [{}])[0].get('content', [{}])[0].get('file_url') != 'https://example.com/report.pdf':
                self.send_response(400); self.end_headers(); return
            if request.get('model') == 'gpt-failed':
                body = json.dumps({'id': 'resp-failed', 'object': 'response', 'status': 'failed', 'model': request['model'], 'error': {'code': 'server_error', 'message': 'mock overloaded'}, 'output': []}).encode()
                self.send_response(200); self.send_header('content-type', 'application/json'); self.end_headers(); self.wfile.write(body); return
            if request.get('model') == 'gpt-stream-failed':
                frames = [
                    ('response.created', {'type': 'response.created', 'response': {'id': 'resp-stream-failed', 'object': 'response', 'status': 'in_progress', 'model': request['model'], 'output': []}}),
                    ('response.failed', {'type': 'response.failed', 'response': {'id': 'resp-stream-failed', 'object': 'response', 'status': 'failed', 'model': request['model'], 'error': {'code': 'server_error', 'message': 'mock stream overloaded'}, 'output': []}}),
                ]
                body = ''.join(f'event: {event}\ndata: {json.dumps(data)}\n\n' for event, data in frames).encode()
                self.send_response(200); self.send_header('content-type', 'text/event-stream'); self.end_headers(); self.wfile.write(body); return
            response = {'id': 'resp-stream', 'object': 'response', 'created_at': 11, 'status': 'completed', 'model': request['model'], 'output': [{'id': 'msg-stream', 'type': 'message', 'role': 'assistant', 'status': 'completed', 'content': [{'type': 'output_text', 'text': 'from-responses-stream'}]}], 'usage': {'input_tokens': 4, 'output_tokens': 2, 'total_tokens': 6}}
            frames = [
                ('response.created', {'type': 'response.created', 'response': {**response, 'status': 'in_progress', 'output': [], 'usage': None}}),
                ('response.output_text.delta', {'type': 'response.output_text.delta', 'output_index': 0, 'content_index': 0, 'delta': 'from-responses-stream'}),
                ('response.completed', {'type': 'response.completed', 'response': response}),
            ]
            body = ''.join(f'event: {event}\ndata: {json.dumps(data)}\n\n' for event, data in frames).encode()
            self.send_response(200); self.send_header('content-type', 'text/event-stream'); self.end_headers(); self.wfile.write(body); return
        if endpoint == 'convert':
            if self.headers.get('anthropic-beta') or self.headers.get('anthropic-version'):
                self.send_response(400); self.end_headers(); return
            malformed_tools = any(tool.get('type') != 'function' or not tool.get('function', {}).get('name') for tool in request.get('tools', []))
            bad_format = request.get('response_format', {}).get('type') == 'json_schema' and 'json_schema' not in request.get('response_format', {})
            bad_choice = isinstance(request.get('tool_choice'), dict) and not request['tool_choice'].get('function', {}).get('name')
            if self.path != '/v1/chat/completions' or not isinstance(request.get('messages'), list) or 'max_tool_calls' in request or 'prompt_cache_key' in request or malformed_tools or bad_format or bad_choice:
                self.send_response(400); self.end_headers(); return
            body = json.dumps({'id': 'chat-converted', 'object': 'chat.completion', 'created': 10, 'model': request['model'], 'choices': [{'index': 0, 'message': {'role': 'assistant', 'content': 'from-openai'}, 'finish_reason': 'stop'}], 'usage': {'prompt_tokens': 6, 'completion_tokens': 2, 'total_tokens': 8, 'cost': 0.0042}}).encode()
            self.send_response(200); self.send_header('content-type', 'application/json'); self.end_headers(); self.wfile.write(body); return
        if request.get('model') == 'provider-error':
            body = json.dumps({'error': {'message': 'provider exploded', 'type': 'server_error'}}).encode()
            self.send_response(500); self.send_header('content-type', 'application/json'); self.send_header('x-yabane-error-origin', 'yabane'); self.send_header('x-yabane-request-id', 'req-forged'); self.end_headers(); self.wfile.write(body); return
        if endpoint == 'versioned' and self.path != '/v2/chat/completions':
            # A Provider that versions its API itself has no `/v2/v1/...` route.
            self.send_response(404); self.end_headers(); return
        if endpoint == 'ck-e2e-12345678':
            # PROXY-64 / ENDPOINT-45: a CodeBuddy (CN) Endpoint is streaming-only and
            # owns the client identity it sends, so record the exact request and
            # answer as SSE.
            with open('codebuddy-requests.jsonl', 'a') as handle:
                handle.write(json.dumps({'path': self.path, 'headers': dict(self.headers), 'body': request}, sort_keys=True) + '\n')
            version = self.headers.get('x-ide-version', '')
            expected_agent = f'CLI/{version} CodeBuddy/{version}'
            # PROXY-65: the verified CN request rejects developer instructions.
            has_developer = any(message.get('role') == 'developer' for message in request.get('messages', []))
            if not version or self.headers.get('user-agent') != expected_agent or has_developer or request.get('test_channel_failure'):
                body = json.dumps({'code': 11128, 'msg': 'Illegal API invocation from an unapproved channel', 'requestId': 'channel-fixture'}).encode()
                self.send_response(400); self.send_header('content-type', 'application/json'); self.end_headers(); self.wfile.write(body); return
            frames = [
                {'id': self.headers.get('x-request-id', ''), 'object': 'chat.completion.chunk', 'created': 1, 'model': request.get('model'), 'choices': [{'index': 0, 'delta': {'role': 'assistant', 'content': 'from-codebuddy'}, 'finish_reason': None}]},
                {'id': self.headers.get('x-request-id', ''), 'object': 'chat.completion.chunk', 'created': 1, 'model': request.get('model'), 'choices': [{'index': 0, 'delta': {}, 'finish_reason': 'stop'}], 'usage': {'prompt_tokens': 5, 'completion_tokens': 2, 'total_tokens': 7}},
            ]
            body = ''.join(f'data: {json.dumps(frame)}\n\n' for frame in frames).encode() + b'data: [DONE]\n\n'
            self.send_response(200); self.send_header('content-type', 'text/event-stream'); self.end_headers(); self.wfile.write(body); return
        body = json.dumps({'endpoint': endpoint, 'model': request['model'], 'headers': {'x-provider': self.headers.get('x-provider'), 'x-endpoint': self.headers.get('x-endpoint'), 'cookie': self.headers.get('cookie')}, 'extra': request.get('extra'), 'endpoint_extra': request.get('endpoint_extra'), 'messages': request.get('messages'), 'usage': {'prompt_tokens': 1200, 'completion_tokens': 300, 'prompt_tokens_details': {'cached_tokens': 200}, 'cost': 0.0042}}).encode()
        self.send_response(200); self.send_header('content-type', 'application/json'); self.send_header('set-cookie', 'yabane_session=upstream'); self.end_headers(); self.wfile.write(body)
    def log_message(self, *_): pass

ThreadingHTTPServer(('127.0.0.1', int(sys.argv[1])), Handler).serve_forever()
PY
python3 upstream.py "$upstream_port" & upstream_pid=$!
status() { curl -sS -o response.json -w '%{http_code}' "$@"; }
admin() { curl -sS -b "$cookie" "$@"; }
admin_status() { curl -sS -b "$cookie" -o response.json -w '%{http_code}' "$@"; }
[[ $(status "$base/v1/models") == 401 ]]
[[ $(admin_status -X POST "$base/admin/providers/missing/models/refresh") == 404 ]]
extensions=$(admin -f "$base/admin/extensions")
[[ $(printf '%s' "$extensions" | jq -r '.[] | select(.id == "request-defaults") | [.implementation, (.api_version | tostring), (.hooks | join(","))] | join(":")') == native_rust:1:upstream_request,upstream_headers ]]
[[ $(printf '%s' "$extensions" | jq -r '.[] | select(.id == "traffic-capture") | [.implementation, (.api_version | tostring), (.hooks | join(",")), (.enabled | tostring)] | join(":")') == native_rust:1:upstream_exchange:true ]]
[[ $(printf '%s' "$extensions" | jq -r '.[] | select(.id == "openai-subscription") | [.implementation, (.api_version | tostring), (.hooks | join(",")), (.enabled | tostring)] | join(":")') == native_rust:1:provider_endpoint:true ]]
[[ $(printf '%s' "$extensions" | jq -r '.[] | select(.id == "codebuddy") | [.implementation, (.api_version | tostring), (.hooks | join(",")), (.enabled | tostring)] | join(":")') == native_rust:1:provider_endpoint:true ]]
# Identity kinds belong to the Endpoint type that declares them, so the console
# and the API describe a credential with the declaration's own words; the wording
# itself is copy, so it is not pinned here.
[[ $(admin -f "$base/admin/endpoint-types" | jq -r '[.[] | select(.id == "openai_codex") | [.native, (.sign_in.device_code | tostring), (.credential_kinds | map(.id + ":" + .flow) | join(","))] | join("|")] | join("")') == 'false|true|openai_subscription:subscription' ]]
[[ $(admin -f "$base/admin/endpoint-types" | jq -r '[.[] | select(.id == "anthropic") | [.label, (.native | tostring), (.credential_kinds | map(.id + ":" + .flow) | join(","))] | join("|")] | join("")') == 'Anthropic|true|secret:secret' ]]
# A CodeBuddy (CN) Endpoint type fixes no base URL, so the administrator supplies
# the deployment root and keeps it editable, and owns exactly one pasted secret
# (ENDPOINT-45).
[[ $(admin -f "$base/admin/endpoint-types" | jq -r '[.[] | select(.id == "codebuddy_cn") | [(.label), (.native | tostring), (.fixed_base_url // "editable"), (.credential_kinds | map(.id + ":" + .flow) | join(","))] | join("|")] | join("")') == 'CodeBuddy (CN)|false|editable|codebuddy_api_key:secret' ]]
[[ $(printf '%s' "$extensions" | jq -r '.[] | select(.id == "codebuddy") | [.endpoint_types[].id] | join(",")') == codebuddy_cn ]]
# An OpenAI Endpoint type that signs in with ChatGPT fixes its own connection,
# owns one signed-in account kind, and offers browser sign-in alone (ENDPOINT-46).
[[ $(printf '%s' "$extensions" | jq -r '.[] | select(.id == "openai") | [.implementation, (.api_version | tostring), (.hooks | join(",")), (.enabled | tostring), (.endpoint_types | map(.id) | join(","))] | join(":")') == native_rust:1:provider_endpoint:true:openai ]]
[[ $(admin -f "$base/admin/endpoint-types" | jq -r '[.[] | select(.id == "openai") | [(.label), (.native | tostring), (.deprecated | tostring), (.fixed_base_url // "editable"), (.sign_in.device_code | tostring), (.sign_in.browser | tostring), (.credential_kinds | map(.id + ":" + .flow) | join(","))] | join("|")] | join("")') == 'ChatGPT subscription|false|false|https://api.openai.com/v1|false|true|openai_account:subscription' ]]
[[ $(admin -f "$base/admin/endpoint-types" | jq -r '[.[] | select(.id == "openai_codex") | [(.deprecated | tostring)] | join("|")] | join("")') == 'true' ]]
# A type that offers browser sign-in alone must not be asked for a device code,
# and its browser flow registers the loopback address that this flow needs.
[[ $(admin_status -X POST "$base/admin/endpoint-types/openai/sign-in/device-code" -H 'content-type: application/json' -d '{"provider_id":"openai-no-device","provider_name":"No device"}') == 400 ]]
[[ $(jq -r '.error.message' response.json) == "ChatGPT subscription does not offer device-code sign-in" ]]
openai_oauth=$(admin -f -X POST "$base/admin/endpoint-types/openai/sign-in/oauth" -H 'content-type: application/json' -d '{"provider_id":"openai-platform","provider_name":"OpenAI Platform","endpoint_id":"openai"}')
openai_oauth_url=$(printf '%s' "$openai_oauth" | jq -r .authorization_url)
[[ $(printf '%s' "$openai_oauth" | jq -r .redirect_uri) == 'http://127.0.0.1:1455/auth/callback' ]]
[[ $openai_oauth_url == https://auth.openai.com/api/accounts/authorize\?* ]]
# Registration starts from the dynamic entrypoint and identifies this host, and
# neither the entrypoint nor the Codex client is what it saves (ENDPOINT-47).
[[ $openai_oauth_url == *client_id=dynamic_agent_client* ]]
[[ $openai_oauth_url == *agent_name_hint=Yabane* ]]
[[ $openai_oauth_url == *ext_agent_host_id=urn%3Auuid%3A* ]]
[[ $openai_oauth_url == *resource=https%3A%2F%2Fapi.openai.com%2Fv1* ]]
[[ $openai_oauth_url == *redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback* ]]
[[ $openai_oauth_url == *code_challenge_method=S256* ]]
[[ $openai_oauth_url == *scope=*chatgpt.tokens.use.direct* ]]
[[ $openai_oauth_url != *app_EMoamEEZ73f0CkXaXp7hrann* ]]
# A callback without the issued client identifier cannot be exchanged, so it is
# refused instead of falling back to the registration entrypoint.
openai_oauth_id=$(printf '%s' "$openai_oauth" | jq -r .id)
[[ $(admin_status -X POST "$base/admin/endpoint-types/openai/sign-in/oauth/$openai_oauth_id/complete" -H 'content-type: application/json' -d '{"redirect_url":"http://localhost:1455/auth/callback?code=code&state=state&client_id=issued"}') == 400 ]]
[[ $(jq -r '.error.message' response.json) == "Callback URL must start with http://127.0.0.1:1455/auth/callback" ]]
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "subscription-fixture") | [.endpoints[0].fixed_base_url, (.endpoints[0].sign_in.browser | tostring), .endpoints[0].credentials[0].kind_label] | join("|")') == 'https://chatgpt.com/backend-api|true|OAuth account' ]]
# A policy stored in the earlier honored-Retry-After shape reads back as the delay
# source it always meant, and reads back as the disabled fixed source here.
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "subscription-fixture") | .endpoints[0].rate_limit_cooldown | [.seconds, .mode] | join(",")') == 0,fixed ]]
[[ $(printf '%s' "$extensions" | jq -r '.[] | select(.id == "openai-subscription") | [.endpoint_types[].id] | join(",")') == openai_codex ]]
# DISCOVERY-06: the Codex backend serves no `/models` operation, so an explicit
# refresh publishes the Endpoint type's own catalog instead of calling one. The
# catalog mirrors pi-ai's `openai-codex` provider catalog: a model pi-ai removed
# because the backend stopped serving it must not be offered here, and a model
# pi-ai added must be. In 1.6.0 GPT-5.3 Codex Spark and GPT-5.5 are absent;
# GPT-6.1 Terra, GPT-6.2 Astra and GPT-6.2 Sol are present.
[[ $(admin -f -X POST "$base/admin/providers/subscription-fixture/models/refresh" | jq -r '.models | join(",")') == 'gpt-5.6-luna,gpt-5.6-sol,gpt-5.6-terra,gpt-6-astra,gpt-6-luna,gpt-6-sol,gpt-6.1-sol,gpt-6.1-terra,gpt-6.2-astra,gpt-6.2-sol' ]]
# An Endpoint type that owns its own identity refuses pasted secrets, and one
# that owns its own sign-in cannot be created through the plain Endpoint API.
[[ $(admin_status -X POST "$base/admin/providers/subscription-fixture/credentials" -H 'content-type: application/json' -d '{"endpoint_id":"chatgpt","name":"Pasted key","secret":"sk-not-subscription","weight":100}') == 400 ]]
[[ $(admin_status -X POST "$base/admin/providers" -H 'content-type: application/json' -d '{"id":"pasted-subscription","name":"Pasted subscription","endpoint":{"id":"chatgpt","api_type":"openai_codex","base_url":"https://chatgpt.com/backend-api","requires_credential":true,"credential_secret":"sk-test"}}') == 400 ]]
# Connecting an account is addressed by Endpoint type: a native type has no
# sign-in flow, while a type no enabled Extension provides is reported as such.
[[ $(admin_status -X POST "$base/admin/endpoint-types/anthropic/sign-in/device-code" -H 'content-type: application/json' -d '{"provider_id":"unavailable","provider_name":"Unavailable"}') == 400 ]]
[[ $(jq -r '.error.message' response.json) == "Endpoint type 'anthropic' has no sign-in flow" ]]
[[ $(admin_status -X POST "$base/admin/endpoint-types/mystery_provider/sign-in/device-code" -H 'content-type: application/json' -d '{"provider_id":"unavailable","provider_name":"Unavailable"}') == 409 ]]
[[ $(jq -r '.error.message' response.json) == "Endpoint type 'mystery_provider' is not available because its Extension is not enabled" ]]
# Provider Endpoint Extensions remain independently switchable. Their configured
# resources are retained but unavailable until the implementation is enabled again.
[[ $(admin -f -X PATCH "$base/admin/extensions/openai-subscription" -H 'content-type: application/json' -d '{"enabled":false}' | jq -r .enabled) == false ]]
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "subscription-fixture") | .endpoints[0].id') == chatgpt ]]
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "subscription-fixture") | [.endpoints[0].credentials[] | .kind] | join(",")') == openai_subscription,openai_subscription ]]
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "subscription-fixture") | [.endpoints[0].credentials[] | .name] | join(",")') == OpenAI\ account,OpenAI\ account\ 2 ]]
[[ $(admin -f "$base/admin/providers" | jq '[.[] | select(.id == "subscription-fixture") | .endpoints[0].credentials[] | [has("access_token"), has("refresh_token"), has("account_id")]] | add | any') == false ]]
admin -f -X PATCH "$base/admin/auth" -H 'content-type: application/json' -d '{"enabled":false}' >/dev/null
[[ $(status -X POST "$base/v1/responses" -H 'content-type: application/json' -d '{"model":"subscription-fixture/gpt-5.2","input":"test"}') == 400 ]]
[[ $(jq -r '.error.message' response.json) == "Endpoint type 'openai_codex' is not available because its Extension is not enabled" ]]
[[ $(admin_status -X POST "$base/admin/providers" -H 'content-type: application/json' -d '{"id":"disabled-endpoint-type","name":"Disabled","endpoint":{"id":"chatgpt","api_type":"openai_codex","base_url":"https://chatgpt.com/backend-api","requires_credential":true,"credential_secret":"sk-test"}}') == 400 ]]
[[ $(jq -r '.error.message' response.json) == "Endpoint type 'openai_codex' is not available because its Extension is not enabled" ]]
[[ $(admin_status -X POST "$base/admin/endpoint-types/openai_codex/sign-in/device-code" -H 'content-type: application/json' -d '{"provider_id":"unavailable","provider_name":"Unavailable"}') == 409 ]]
[[ $(jq -r '.error.message' response.json) == "Endpoint type 'openai_codex' is not available because its Extension is not enabled" ]]
# Automatic routing can bypass the unavailable Extension-owned Endpoint when
# another configured Endpoint remains eligible for a model.
admin -f -X POST "$base/admin/providers/subscription-fixture/endpoints" -H 'content-type: application/json' -d "{\"id\":\"fallback\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"socks5_proxy\":null,\"requires_credential\":true,\"credential_secret\":\"one\"}" >/dev/null
# The Endpoint was just added, so its models are still being discovered. Wait for
# the catalog before asking for a model that only the fallback Endpoint serves.
for _ in $(seq 1 100); do
  admin -f "$base/admin/providers" | jq -e '.[] | select(.id == "subscription-fixture") | .model_endpoints | has("custom-model")' >/dev/null && break
  sleep .05
done
fallback_response=$(curl -sf -X POST "$base/v1/responses" -H 'content-type: application/json' -d '{"model":"subscription-fixture/custom-model","input":"test"}')
[[ $(printf '%s' "$fallback_response" | jq -r .endpoint) == one ]]
[[ $(admin_status -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"disabled-subscription","targets":[{"provider_id":"subscription-fixture","endpoint_id":"chatgpt","credential_id":"","upstream_model":"gpt-5.2","weight":100,"enabled":true}]}') == 409 ]]
[[ $(jq -r '.error.message' response.json) == "Enable the Extension that provides Endpoint type 'openai_codex' before routing to this Endpoint" ]]
admin -f -X PATCH "$base/admin/auth" -H 'content-type: application/json' -d '{"enabled":true}' >/dev/null
admin -f -X PATCH "$base/admin/extensions/openai-subscription" -H 'content-type: application/json' -d '{"enabled":true}' >/dev/null
admin -f -X DELETE "$base/admin/providers/subscription-fixture" >/dev/null
[[ $(admin -f "$base/admin/extensions/traffic-capture/status" | jq -r '[.config.active, .config.remaining, .retained] | join(":")') == false:0:0 ]]
created=$(admin -f -X POST "$base/admin/auth/keys" -H 'content-type: application/json' -d '{"note":"E2E unrestricted","expires_at":null,"provider_ids":[]}')
secret=$(printf '%s' "$created" | jq -r .secret)
id=$(printf '%s' "$created" | jq -r .api_key.id)
[[ $secret == sk-* ]]
admin -f "$base/admin/auth" | grep -Fq "$secret"
grep -Fq "$secret" data/auth.json
[[ $(status "$base/v1/models" -H 'Authorization: Basic nope') == 401 ]]
[[ $(status "$base/v1/models" -H 'Authorization: Bearer sk-invalid') == 401 ]]
# Gateway keys are read from `Authorization: Bearer` on all surfaces, and
# `x-api-key` is accepted only on `POST /v1/messages` when `Authorization` is
# absent (never falling back when an explicit `Authorization` fails).
[[ $(status "$base/v1/models" -H "x-api-key: $secret") == 401 ]]
[[ $(status -X POST "$base/v1/chat/completions" -H "x-api-key: $secret" -H 'content-type: application/json' -d '{"model":"x","messages":[]}') == 401 ]]
[[ $(status -X POST "$base/v1/messages" -H "Authorization: Bearer invalid" -H "x-api-key: $secret" -H 'anthropic-version: 2023-06-01' -H 'content-type: application/json' -d '{"model":"x","max_tokens":1,"messages":[]}') == 401 ]]
[[ $(status -X POST "$base/v1/messages" -H "x-api-key: $secret" -H 'anthropic-version: 2023-06-01' -H 'content-type: application/json' -d '{"model":"x","max_tokens":1,"messages":[]}') == 400 ]]
[[ $(status "$base/v1/models" -H "Authorization: Bearer $secret") == 200 ]]
future_expiry=$(($(date +%s) + 3600))
admin -f -X PATCH "$base/admin/auth/keys/$id" -H 'content-type: application/json' -d "{\"note\":\"Edited note\",\"expires_at\":$future_expiry,\"provider_ids\":[]}" >/dev/null
edited_key=$(admin -f "$base/admin/auth" | jq -c ".api_keys[] | select(.id == \"$id\")")
[[ $(printf '%s' "$edited_key" | jq -r .note) == "Edited note" ]]
[[ $(printf '%s' "$edited_key" | jq -r .expires_at) == "$future_expiry" ]]
[[ $(printf '%s' "$edited_key" | jq -r .secret) == "$secret" ]]
# PATCH updates only supplied fields; editing a note must not silently clear expiry or scope.
admin -f -X PATCH "$base/admin/auth/keys/$id" -H 'content-type: application/json' -d '{"note":"Note only"}' >/dev/null
[[ $(admin -f "$base/admin/auth" | jq -r ".api_keys[] | select(.id == \"$id\") | .expires_at") == "$future_expiry" ]]
[[ $(status "$base/v1/models" -H "Authorization: Bearer $secret") == 200 ]]
# An explicitly null expiry clears a previously configured expiration.
admin -f -X PATCH "$base/admin/auth/keys/$id" -H 'content-type: application/json' -d '{"note":"Never expires","expires_at":null,"provider_ids":[]}' >/dev/null
[[ $(admin -f "$base/admin/auth" | jq -r ".api_keys[] | select(.id == \"$id\") | .expires_at") == "null" ]]
[[ $(status "$base/v1/models" -H "Authorization: Bearer $secret") == 200 ]]
[[ $(admin_status -X PATCH "$base/admin/auth/keys/$id" -H 'content-type: application/json' -d '{"note":"expired","expires_at":1,"provider_ids":[]}') == 400 ]]
[[ $(admin_status -X PATCH "$base/admin/auth/keys/$id" -H 'content-type: application/json' -d '{"note":"bad scope","expires_at":null,"provider_ids":["missing"]}') == 400 ]]
admin -f -X DELETE "$base/admin/auth/keys/$id" >/dev/null
[[ $(status "$base/v1/models" -H "Authorization: Bearer $secret") == 401 ]]
[[ $(admin_status -X POST "$base/admin/auth/keys" -H 'content-type: application/json' -d '{"note":"expired","expires_at":1,"provider_ids":[]}') == 400 ]]
[[ $(admin_status -X POST "$base/admin/auth/keys" -H 'content-type: application/json' -d '{"note":"bad scope","expires_at":null,"provider_ids":["missing"]}') == 400 ]]
# `date +%s` truncates to a whole second, so a key that expires one second from
# now is already in the past when the round trip takes longer than the fraction
# of the current second that is left. Leave a margin so the key is comfortably
# in the future when the server validates it, and still expires before the sleep
# below is over.
short_expiry=$(($(date +%s) + 2))
expiring=$(admin -f -X POST "$base/admin/auth/keys" -H 'content-type: application/json' -d "{\"note\":\"Short lived\",\"expires_at\":$short_expiry,\"provider_ids\":[]}")
expiring_secret=$(printf '%s' "$expiring" | jq -r .secret)
expiring_id=$(printf '%s' "$expiring" | jq -r .api_key.id)
sleep 2
[[ $(status "$base/v1/models" -H "Authorization: Bearer $expiring_secret") == 401 ]]
[[ $(jq -r '.error.message' response.json) == "API key has expired" ]]
# Editing an expired key to remove expiry reactivates the same secret.
admin -f -X PATCH "$base/admin/auth/keys/$expiring_id" -H 'content-type: application/json' -d '{"note":"Reactivated","expires_at":null,"provider_ids":[]}' >/dev/null
[[ $(status "$base/v1/models" -H "Authorization: Bearer $expiring_secret") == 200 ]]
[[ $(admin_status -X POST "$base/admin/providers" -H 'content-type: application/json' -d '{"id":"bad-proxy","name":"Bad proxy","endpoint":{"api_type":"openai_compatible","base_url":"http://127.0.0.1:1/v1","socks5_proxy":"http://127.0.0.1:1080","requires_credential":false,"credential_secret":null}}') == 400 ]]
[[ $(admin_status -X POST "$base/admin/endpoint-types/openai_codex/sign-in/device-code" -H 'content-type: application/json' -d '{"provider_id":"bad-subscription-proxy","provider_name":"Bad subscription proxy","endpoint_id":"chatgpt","socks5_proxy":"http://127.0.0.1:1080"}') == 400 ]]
[[ $(admin_status -X POST "$base/admin/endpoint-types/openai_codex/sign-in/oauth" -H 'content-type: application/json' -d '{"provider_id":"bad-oauth-proxy","provider_name":"Bad OAuth proxy","endpoint_id":"chatgpt","socks5_proxy":"https://127.0.0.1:1080"}') == 400 ]]
browser_oauth=$(admin -f -X POST "$base/admin/endpoint-types/openai_codex/sign-in/oauth" -H 'content-type: application/json' -d '{"provider_id":"browser-oauth","provider_name":"Browser OAuth","endpoint_id":"chatgpt"}')
browser_oauth_id=$(printf '%s' "$browser_oauth" | jq -r .id)
browser_oauth_url=$(printf '%s' "$browser_oauth" | jq -r .authorization_url)
[[ -n $browser_oauth_id && $browser_oauth_url == https://auth.openai.com/oauth/authorize\?* ]]
[[ $browser_oauth_url == *client_id=app_EMoamEEZ73f0CkXaXp7hrann* ]]
[[ $browser_oauth_url == *redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback* ]]
[[ $browser_oauth_url == *code_challenge_method=S256* ]]
# The callback address belongs to the Endpoint type that declared it, so the
# flow publishes the address it registered instead of one Core assumes.
[[ $(printf '%s' "$browser_oauth" | jq -r .redirect_uri) == 'http://localhost:1455/auth/callback' ]]
# Another spelling of the same port is a different registered address, and a
# callback the flow does not own is rejected before any token exchange.
[[ $(admin_status -X POST "$base/admin/endpoint-types/openai_codex/sign-in/oauth/$browser_oauth_id/complete" -H 'content-type: application/json' -d '{"redirect_url":"http://127.0.0.1:1455/auth/callback?code=code&state=state"}') == 400 ]]
[[ $(jq -r '.error.message' response.json) == "Callback URL must start with http://localhost:1455/auth/callback" ]]
[[ $(admin_status -X POST "$base/admin/endpoint-types/openai_codex/sign-in/oauth/$browser_oauth_id/complete" -H 'content-type: application/json' -d '{"redirect_url":"http://localhost:1455/auth/callback?code=code&state=wrong"}') == 400 ]]
[[ $(jq -r '.error.message' response.json) == "The callback state does not match this sign-in" ]]
[[ $(admin_status -X POST "$base/admin/providers" -H 'content-type: application/json' -d '{"id":"bad-operation-url","name":"Bad operation URL","endpoint":{"api_type":"openai_compatible","base_url":"https://example.com/v1/responses","requires_credential":false,"credential_secret":null}}') == 400 ]]
# Nested OpenAI-compatible roots, including OpenCode Go's /zen/go/v1 shape, append /models at that shared root.
[[ $(admin_status -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"nested-root\",\"name\":\"Nested root\",\"endpoint\":{\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/nested/v1\",\"requires_credential\":true,\"credential_secret\":\"nested\"}}") == 204 ]]
admin -f -X POST "$base/admin/providers/nested-root/models/refresh" >/dev/null
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "nested-root") | .discovered_models[0]') == nested-model ]]
admin -f -X DELETE "$base/admin/providers/nested-root" >/dev/null
for provider in allowed denied; do
  admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"$provider\",\"name\":\"$provider\",\"endpoint\":{\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:1/v1\",\"requires_credential\":false,\"credential_secret\":null}}" >/dev/null
done
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"multi\",\"name\":\"Multi endpoint\",\"endpoint\":{\"id\":\"one\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"socks5_proxy\":null,\"requires_credential\":true,\"credential_secret\":\"one\"}}" >/dev/null
admin -f -X POST "$base/admin/providers/multi/endpoints" -H 'content-type: application/json' -d "{\"id\":\"two\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"socks5_proxy\":null,\"requires_credential\":true,\"credential_secret\":\"two\"}" >/dev/null
admin -f -X PATCH "$base/admin/providers/multi" -H 'content-type: application/json' -d '{"id":"multi","name":"Renamed provider"}' >/dev/null
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "multi") | [.id, .name] | join(":")') == multi:Renamed\ provider ]]
[[ $(admin_status -X PATCH "$base/admin/providers/multi" -H 'content-type: application/json' -d '{"id":"renamed"}') == 400 ]]
[[ $(admin_status -X PATCH "$base/admin/providers/multi" -H 'content-type: application/json' -d '{"name":"  "}') == 400 ]]
admin -f -X PATCH "$base/admin/providers/multi/endpoints/two" -H 'content-type: application/json' -d "{\"id\":\"two\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1/\",\"socks5_proxy\":null,\"requires_credential\":true}" >/dev/null
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "multi") | .endpoints[] | select(.id == "two") | .base_url') == "http://127.0.0.1:$upstream_port/v1" ]]
[[ $(admin_status -X PATCH "$base/admin/providers/multi/endpoints/two" -H 'content-type: application/json' -d "{\"id\":\"one\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"socks5_proxy\":null,\"requires_credential\":true}") == 409 ]]
[[ $(admin_status -X PATCH "$base/admin/providers/multi/endpoints/two" -H 'content-type: application/json' -d "{\"id\":\"Bad ID\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"socks5_proxy\":null,\"requires_credential\":true}") == 400 ]]
# The mock identifies endpoints from their bearer credentials.
# Discovery and inference must map unique models to the endpoint that reported them.
admin -f -X POST "$base/admin/providers/multi/models/refresh" >/dev/null
providers_json=$(admin -f "$base/admin/providers")
[[ $(printf '%s' "$providers_json" | jq -r '.[] | select(.id == "multi") | .model_endpoints["model-a"][0]') == one ]]
[[ $(printf '%s' "$providers_json" | jq -r '.[] | select(.id == "multi") | .model_endpoints["model-b"][0]') == two ]]
[[ $(printf '%s' "$providers_json" | jq -r '.[] | select(.id == "multi") | .model_endpoints["shared"] | join(",")') == one,two ]]
# Shared models use the first configured compatible endpoint by default and accept an explicit preference.
shared_default=$(curl -sf -D shared-response.headers -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $(admin -f -X POST "$base/admin/auth/keys" -H 'content-type: application/json' -d '{"note":"Shared model setup","expires_at":null,"provider_ids":[]}' | jq -r .secret)" -H 'Cookie: yabane_session=caller-secret' -H 'content-type: application/json' -d '{"model":"multi/shared","messages":[]}')
[[ $(printf '%s' "$shared_default" | jq -r .endpoint) == one ]]
[[ $(printf '%s' "$shared_default" | jq -r '.headers.cookie') == null ]]
! grep -qi '^set-cookie:' shared-response.headers
admin -f -X PATCH "$base/admin/providers/multi/model-endpoint-preferences" -H 'content-type: application/json' -d '{"preferences":[{"model":"shared","api_type":"openai_compatible","endpoint_id":"two"}]}' >/dev/null
providers_json=$(admin -f "$base/admin/providers")
[[ $(printf '%s' "$providers_json" | jq -r '.[] | select(.id == "multi") | .model_endpoint_preferences[0].endpoint_id') == two ]]
[[ $(admin_status -X PATCH "$base/admin/providers/multi/model-endpoint-preferences" -H 'content-type: application/json' -d '{"preferences":[{"model":"model-a","api_type":"openai_compatible","endpoint_id":"two"}]}') == 400 ]]
# Renaming an Endpoint keeps credentials attached and atomically rewrites every current
# reference without invalidating model discovery when connection settings are unchanged.
admin -f -X PATCH "$base/admin/providers/multi" -H 'content-type: application/json' -d '{"extra_headers":{"x-provider":"yes"},"extra_body":{"extra":"provider"},"defaults_endpoint_ids":["two"]}' >/dev/null
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"rename-fixture","targets":[{"provider_id":"multi","endpoint_id":"two","credential_id":"default","upstream_model":"model-b","weight":100}]}' >/dev/null
admin -f -X PATCH "$base/admin/extensions/traffic-capture/status" -H 'content-type: application/json' -d '{"active":false,"remaining":0,"expires_at":null,"provider_id":"multi","endpoint_id":"two","model":"","body_limit":1024,"retention_days":1,"redacted_headers":[]}' >/dev/null
admin -f -X PATCH "$base/admin/providers/multi/endpoints/two" -H 'content-type: application/json' -d "{\"id\":\"regional\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"socks5_proxy\":null,\"requires_credential\":true}" >/dev/null
providers_json=$(admin -f "$base/admin/providers")
[[ $(printf '%s' "$providers_json" | jq -r '.[] | select(.id == "multi") | .endpoints[] | select(.id == "regional") | .credentials[0].id') == default ]]
[[ $(printf '%s' "$providers_json" | jq -r '.[] | select(.id == "multi") | [.model_endpoints["model-b"][0], .model_endpoint_preferences[0].endpoint_id, .defaults_endpoint_ids[0]] | join(":")') == regional:regional:regional ]]
[[ $(admin -f "$base/admin/routes" | jq -r '.[] | select(.pattern == "rename-fixture") | .targets[0].endpoint_id') == regional ]]
[[ $(admin -f "$base/admin/extensions/traffic-capture/status" | jq -r .config.endpoint_id) == regional ]]
active_rename_expiry=$(($(date +%s) + 600))
admin -f -X PATCH "$base/admin/extensions/traffic-capture/status" -H 'content-type: application/json' -d "{\"active\":true,\"remaining\":1,\"expires_at\":$active_rename_expiry,\"provider_id\":\"multi\",\"endpoint_id\":\"regional\",\"model\":\"\",\"body_limit\":1024,\"retention_days\":1,\"redacted_headers\":[]}" >/dev/null
[[ $(admin_status -X PATCH "$base/admin/providers/multi/endpoints/regional" -H 'content-type: application/json' -d "{\"id\":\"blocked-while-capturing\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"socks5_proxy\":null,\"requires_credential\":true}") == 409 ]]
admin -f -X POST "$base/admin/extensions/traffic-capture/stop" >/dev/null
admin -f -X PATCH "$base/admin/providers/multi/endpoints/regional" -H 'content-type: application/json' -d "{\"id\":\"two\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"socks5_proxy\":null,\"requires_credential\":true}" >/dev/null
admin -f -X DELETE "$base/admin/routes/rename-fixture" >/dev/null
admin -f -X PATCH "$base/admin/providers/multi" -H 'content-type: application/json' -d '{"extra_headers":{},"extra_body":{},"defaults_endpoint_ids":[]}' >/dev/null
scoped=$(admin -f -X POST "$base/admin/auth/keys" -H 'content-type: application/json' -d '{"note":"Scoped","expires_at":null,"provider_ids":["allowed"]}')
scoped_secret=$(printf '%s' "$scoped" | jq -r .secret)
# Provider scope is carried from the authorization middleware to model listing and inference.
model_scoped=$(admin -f -X POST "$base/admin/auth/keys" -H 'content-type: application/json' -d '{"note":"Scoped model listing","expires_at":null,"provider_ids":["multi"]}')
model_scoped_id=$(printf '%s' "$model_scoped" | jq -r .api_key.id)
model_scoped_secret=$(printf '%s' "$model_scoped" | jq -r .secret)
multi_provider_scoped=$(admin -f -X POST "$base/admin/auth/keys" -H 'content-type: application/json' -d '{"note":"Multi-provider scope","expires_at":null,"provider_ids":["multi","allowed"]}')
multi_provider_scoped_id=$(printf '%s' "$multi_provider_scoped" | jq -r .api_key.id)
scoped_models=$(curl -fsS "$base/v1/models" -H "Authorization: Bearer $model_scoped_secret")
[[ $(printf '%s' "$scoped_models" | jq '.data | length') -gt 0 ]]
[[ $(printf '%s' "$scoped_models" | jq '[.data[] | select(.id | startswith("multi/") | not)] | length') == 0 ]]
[[ $(status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $scoped_secret" -H 'content-type: application/json' -d '{"model":"denied/model","messages":[]}') == 403 ]]
[[ $(status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $scoped_secret" -H 'content-type: application/json' -d '{"model":"allowed/model","messages":[]}') == 502 ]]
connection_failure_logs=$(admin -f "$base/admin/activity/logs?since=0&limit=1000")
[[ $(printf '%s' "$connection_failure_logs" | jq '[.[] | select(.model == "allowed/model" and .status == 502 and .gateway_ms != null and .upstream_response_ms != null and .first_byte_ms == null and .upstream_streaming == false and .failure.stage == "upstream_connect" and .failure.category == "connect_failed")] | length') == 1 ]]
unrestricted=$(admin -f -X POST "$base/admin/auth/keys" -H 'content-type: application/json' -d '{"note":"Multi endpoint","expires_at":null,"provider_ids":[]}')
unrestricted_id=$(printf '%s' "$unrestricted" | jq -r .api_key.id)
unrestricted_prefix=$(printf '%s' "$unrestricted" | jq -r .api_key.prefix)
unrestricted_secret=$(printf '%s' "$unrestricted" | jq -r .secret)

# PROXY-65: use the same instruction and tool history for an ordinary Endpoint
# and CodeBuddy; only CodeBuddy may adapt developer roles. Nested roles are data.
cat >instruction-role-request.json <<'JSON'
{"messages":[{"role":"system","content":"Existing instructions"},{"role":"developer","content":"First instructions","name":"app"},{"role":"user","content":"hi"},{"role":"assistant","content":null,"reasoning_content":"kept","tool_calls":[{"id":"call-1","type":"function","function":{"name":"lookup","arguments":"{ }"}}]},{"role":"tool","tool_call_id":"call-1","content":"result"},{"role":"developer","content":[{"type":"text","text":"Later instructions"}],"metadata":{"role":"developer"}},{"role":"user","content":"continue"}],"tools":[{"type":"function","function":{"name":"lookup","parameters":{"type":"object","properties":{"role":{"type":"string","const":"developer"}}}}}],"tool_choice":"auto","reasoning_effort":"max","max_completion_tokens":32768,"prompt_cache_key":"role-fixture","stream":false}
JSON

# A Provider that versions its API itself owns that version segment: a `/v2` root is
# called at `/v2/chat/completions` and `/v2/models`, never at `/v2/v1/...`.
[[ $(admin_status -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"versioned-root\",\"name\":\"Versioned root\",\"endpoint\":{\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v2\",\"requires_credential\":true,\"credential_secret\":\"versioned\"}}") == 204 ]]
admin -f -X POST "$base/admin/providers/versioned-root/models/refresh" >/dev/null
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "versioned-root") | .discovered_models[0]') == versioned-model ]]
jq '.model = "versioned-root/versioned-model"' instruction-role-request.json >versioned-request.json
versioned_call=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' --data-binary @versioned-request.json)
[[ $(printf '%s' "$versioned_call" | jq -r .endpoint) == versioned ]]
printf '%s' "$versioned_call" | jq -e --slurpfile original instruction-role-request.json '.messages == $original[0].messages' >/dev/null
admin -f -X DELETE "$base/admin/providers/versioned-root" >/dev/null

# ENDPOINT-45 / DISCOVERY-06: a CodeBuddy (CN) Endpoint type owns its catalog
# instead of discovering one, and keeps the administrator's own base URL, so a `/v2`
# deployment root is reached at `/v2/chat/completions`. Its requests carry the
# identity of the client it proxies as, never the caller's own, and a caller-declared
# conversation boundary survives (PROXY-64).
codebuddy_models=$(jq -r '[.[] | select(.id == "codebuddy") | .endpoint_types[].id] | join(",")' <<<"$extensions")
[[ $codebuddy_models == codebuddy_cn ]]
[[ $(admin_status -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"codebuddy\",\"name\":\"CodeBuddy\",\"endpoint\":{\"id\":\"cn\",\"api_type\":\"codebuddy_cn\",\"base_url\":\"http://127.0.0.1:$upstream_port/v2\",\"requires_credential\":true,\"credential_secret\":\"ck-e2e-12345678\"}}") == 204 ]]
# The bundled 2.191.5 CLI snapshot is published without any network discovery;
# removed Hunyuan/Kimi/MiniMax IDs must not survive alongside the new IDs.
[[ $(admin -f -X POST "$base/admin/providers/codebuddy/models/refresh" | jq -r '.models | join(",")') == 'auto,deepseek-v4-pro,deepseek-v4.1-flash,glm-5.2,glm-5.3,glm-5.3-flash,glm-5.3-flashx,glm-5.4,hy4flash,hy4flash-free,hy4std,kimi-k2.8-preview,kimi-k3-2,kimi-k3.1-pro,kimi-k3.1-pro-highspeed,kimi-k3.2-flash,mimo-v2.6-pro,minimax-m3-pay,minimax-m3.1-flash,minimax-m4,minimax-m4-highspeed,qwen4-max,space-bunny,step-5' ]]
admin -f "$base/admin/providers" | jq -e '.[] | select(.id == "codebuddy") | .model_discovery_error == null' >/dev/null
[[ $(curl -sf "$base/v1/models" -H "Authorization: Bearer $unrestricted_secret" | jq -r '[.data[].id | select(startswith("codebuddy/"))] | sort | join(",")') == 'codebuddy/auto,codebuddy/deepseek-v4-pro,codebuddy/deepseek-v4.1-flash,codebuddy/glm-5.2,codebuddy/glm-5.3,codebuddy/glm-5.3-flash,codebuddy/glm-5.3-flashx,codebuddy/glm-5.4,codebuddy/hy4flash,codebuddy/hy4flash-free,codebuddy/hy4std,codebuddy/kimi-k2.8-preview,codebuddy/kimi-k3-2,codebuddy/kimi-k3.1-pro,codebuddy/kimi-k3.1-pro-highspeed,codebuddy/kimi-k3.2-flash,codebuddy/mimo-v2.6-pro,codebuddy/minimax-m3-pay,codebuddy/minimax-m3.1-flash,codebuddy/minimax-m4,codebuddy/minimax-m4-highspeed,codebuddy/qwen4-max,codebuddy/space-bunny,codebuddy/step-5' ]]
admin -f -X PATCH "$base/admin/providers/codebuddy" -H 'content-type: application/json' -d '{"extra_headers":{"x-yabane-from-defaults":"internal-marker"}}' >/dev/null
: >codebuddy-requests.jsonl
jq '.model = "codebuddy/glm-5.3"' instruction-role-request.json >codebuddy-request.json
codebuddy_call=$(curl -sf -D codebuddy-success-headers.txt -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' \
  -H 'x-conversation-id: 0e37df36f0e23361ad6e1b6f1a9f11b9' -H 'x-request-id: caller-trace' -H 'x-user-id: someone-else' -H 'x-ide-version: 9.9.9' -H 'x-agent-runtime: cloud-agent' -H 'User-Agent: caller-agent' -H 'user-agent: another-caller-agent' \
  -H 'X-Yabane-Request-Id: internal-marker' -H 'x-yabane-custom: first-marker' -H 'X-Yabane-Custom: second-marker' -H 'x-caller-note: kept' \
  --data-binary @codebuddy-request.json)
# The deployment answers SSE, and Yabane returns one aggregated response to a caller
# that asked for one.
[[ $(printf '%s' "$codebuddy_call" | jq -r '[.object, .choices[0].message.content, .choices[0].finish_reason, .usage.total_tokens] | join("|")') == 'chat.completion|from-codebuddy|stop|7' ]]
codebuddy_request=$(jq -c 'select(.path != null)' <codebuddy-requests.jsonl | tail -1)
[[ $(printf '%s' "$codebuddy_request" | jq -r .path) == /v2/chat/completions ]]
[[ $(printf '%s' "$codebuddy_request" | jq -r '.headers.authorization') == 'Bearer ck-e2e-12345678' ]]
[[ $(printf '%s' "$codebuddy_request" | jq -r '.headers["x-user-id"]') == anonymous_12345678 ]]
[[ $(printf '%s' "$codebuddy_request" | jq -r '.headers["x-ide-type"] + "|" + .headers["x-ide-version"] + "|" + .headers["x-agent-intent"] + "|" + .headers["x-agent-type"] + "|" + .headers["x-agent-runtime"] + "|" + .headers["x-agent-core"] + "|" + .headers["x-feature-module"] + "|" + .headers["x-client-version"] + "|" + .headers["x-client-product"] + "|" + .headers["x-product"]') == 'CLI|2.191.5|craft|main|local-agent|agent-cli|cli_local|2.191.5|CodeBuddy|SaaS' ]]
[[ $(printf '%s' "$codebuddy_request" | jq -r '.headers["user-agent"]') == 'CLI/2.191.5 CodeBuddy/2.191.5' ]]
[[ $(printf '%s' "$codebuddy_request" | jq '[.headers | keys[] | ascii_downcase | select(startswith("x-yabane-"))] | length') == 0 ]]
[[ $(printf '%s' "$codebuddy_request" | jq -r '.headers["x-caller-note"]') == kept ]]
[[ $(tr -d '\r' <codebuddy-success-headers.txt | awk 'tolower($1) == "x-yabane-request-id:" { print $2 }') == req-* ]]
# A caller cannot name an identity, a client version, or an agent runtime on this
# Endpoint...
[[ $(printf '%s' "$codebuddy_request" | jq -r '.headers["x-ide-version"] != "9.9.9" and .headers["x-agent-runtime"] == "local-agent"') == true ]]
# ...while the conversation and tracing it declared are kept, and the per-exchange
# message identifier is a fresh UUIDv7 in the shape the deployment validates.
[[ $(printf '%s' "$codebuddy_request" | jq -r '.headers["x-conversation-id"]') == 0e37df36f0e23361ad6e1b6f1a9f11b9 ]]
[[ $(printf '%s' "$codebuddy_request" | jq -r '.headers["x-request-id"]') == caller-trace ]]
[[ $(printf '%s' "$codebuddy_request" | jq -r '.headers["x-conversation-message-id"] | test("^[0-9a-f]{12}7[0-9a-f]{3}[89ab][0-9a-f]{15}$")') == true ]]
# The deployment refuses a chat completion that does not ask for a stream, so the
# request is prepared as one whatever the caller sent.
[[ $(printf '%s' "$codebuddy_request" | jq -r '.body.stream') == true ]]
[[ $(printf '%s' "$codebuddy_request" | jq -r '.body.model') == glm-5.3 ]]
# Assert the whole outgoing body, not only the role: content, order, tool history,
# schemas, reasoning and unknown nested fields must survive both adaptations.
printf '%s' "$codebuddy_request" | jq -e --slurpfile original codebuddy-request.json '
  .body == ($original[0] | .model = "glm-5.3" | .stream = true |
    .messages |= map(if .role == "developer" then .role = "system" else . end))' >/dev/null
# An exchange that declares no conversation is a conversation of its own.
curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"codebuddy/kimi-k3-2","messages":[]}' >/dev/null
[[ $(jq -r 'select(.path != null) | .headers["x-conversation-id"]' <codebuddy-requests.jsonl | tail -1) == $(jq -r 'select(.path != null) | .headers["x-conversation-message-id"]' <codebuddy-requests.jsonl | tail -1) ]]
# PROXY-23 / PROXY-43: channel verification can still fail upstream; preserve the
# original JSON and status rather than retrying or treating it as malformed SSE.
[[ $(status -D codebuddy-error-headers.txt -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"codebuddy/glm-5.3","messages":[],"test_channel_failure":true}') == 400 ]]
[[ $(jq -r '[.code, .msg, .requestId] | join("|")' response.json) == '11128|Illegal API invocation from an unapproved channel|channel-fixture' ]]
[[ $(tr -d '\r' <codebuddy-error-headers.txt | awk 'tolower($1) == "x-yabane-error-origin:" { print $2 }') == upstream ]]
[[ $(wc -l <codebuddy-requests.jsonl | tr -d ' ') == 3 ]]
codebuddy_logs=$(admin -f "$base/admin/activity/logs?since=0&limit=1000")
[[ $(printf '%s' "$codebuddy_logs" | jq '[.[] | select(.provider == "codebuddy" and .upstream_streaming == true and .status == 200)] | length') == 2 ]]
[[ $(printf '%s' "$codebuddy_logs" | jq '[.[] | select(.provider == "codebuddy" and .status == 400)] | length') == 1 ]]
admin -f -X DELETE "$base/admin/providers/codebuddy" >/dev/null
echo 'CodeBuddy mock passed: CLI identity, internal header filtering, instruction roles, aggregation, upstream errors'

# A Provider model ID removes only Yabane's first `provider/` segment, so a native
# namespace that begins with the Provider ID survives route authoring and proxying:
# `google/google/gemma-3-27b-it` must reach the Provider as Google's own
# `google/gemma-3-27b-it`, while the accidental repeat of the prefix on a known
# model is still refused.
[[ $(admin_status -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"google\",\"name\":\"Google\",\"endpoint\":{\"id\":\"main\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true,\"credential_secret\":\"namespaced\"}}") == 204 ]]
admin -f -X POST "$base/admin/providers/google/models/refresh" >/dev/null
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "google") | .discovered_models | sort | join(",")') == 'google/gemma-3-27b-it,plain-model' ]]
namespaced_model=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"google/google/gemma-3-27b-it","messages":[]}')
[[ $(printf '%s' "$namespaced_model" | jq -r .model) == 'google/gemma-3-27b-it' ]]
[[ $(admin_status -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"namespaced-alias","targets":[{"provider_id":"google","endpoint_id":"main","credential_id":"default","upstream_model":"google/gemma-3-27b-it","weight":100}]}') == 204 ]]
[[ $(admin_status -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"repeated-prefix-alias","targets":[{"provider_id":"google","endpoint_id":"main","credential_id":"default","upstream_model":"google/plain-model","weight":100}]}') == 400 ]]
curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"namespaced-alias","messages":[]}' >/dev/null
[[ $(admin -f "$base/admin/activity/logs?since=0&limit=1000" | jq '[.[] | select(.model == "namespaced-alias" and .upstream_model == "google/gemma-3-27b-it" and .provider == "google")] | length') -ge 1 ]]
admin -f -X DELETE "$base/admin/providers/google" >/dev/null
[[ $(admin -f "$base/admin/routes" | jq '[.[] | select(.pattern == "namespaced-alias")] | length') == 0 ]]
# Renaming an upstream API key keeps its ID, secret, weight, enabled state, and
# the model-route destination that references it, so routing keeps working.
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"renamed-key-route","targets":[{"provider_id":"multi","endpoint_id":"two","credential_id":"default","upstream_model":"model-b","weight":100}]}' >/dev/null
renamed_key_call=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"renamed-key-route","messages":[]}')
[[ $(printf '%s' "$renamed_key_call" | jq -r .endpoint) == two ]]
admin -f -X PATCH "$base/admin/providers/multi/endpoints/two/credentials/default" -H 'content-type: application/json' -d '{"name":"Regional primary"}' >/dev/null
providers_json=$(admin -f "$base/admin/providers")
[[ $(printf '%s' "$providers_json" | jq -r '.[] | select(.id == "multi") | .endpoints[] | select(.id == "two") | .credentials[] | select(.id == "default") | [.name, (.weight | tostring), (.enabled | tostring)] | join(":")') == Regional\ primary:100:true ]]
[[ $(jq -r '.[] | select(.id == "multi") | .endpoints[] | select(.id == "two") | .credentials[] | select(.id == "default") | .secret' data/providers.json) == two ]]
[[ $(admin -f "$base/admin/routes" | jq -r '.[] | select(.pattern == "renamed-key-route") | .targets[0].credential_id') == default ]]
renamed_key_call=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"renamed-key-route","messages":[]}')
[[ $(printf '%s' "$renamed_key_call" | jq -r .endpoint) == two ]]
[[ $(admin_status -X PATCH "$base/admin/providers/multi/endpoints/two/credentials/default" -H 'content-type: application/json' -d '{"name":"   "}') == 400 ]]
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "multi") | .endpoints[] | select(.id == "two") | .credentials[] | select(.id == "default") | .name') == "Regional primary" ]]
admin -f -X DELETE "$base/admin/routes/renamed-key-route" >/dev/null
# Upstream safety deadlines release requests that stop making progress, including
# streams that keep the TCP connection active with comment-only keepalives.
for timeout_model in timeout-before-headers timeout-idle-stream timeout-keepalive-stream; do
  admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d "{\"pattern\":\"$timeout_model\",\"targets\":[{\"provider_id\":\"multi\",\"endpoint_id\":\"one\",\"credential_id\":\"default\",\"upstream_model\":\"$timeout_model\",\"weight\":100}]}" >/dev/null
done
curl -sS -D timeout-before-headers.headers -o timeout-before-headers.json -w '%{http_code}' -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"timeout-before-headers","messages":[]}' >timeout-before-headers.status & timeout_headers_pid=$!
curl -sS -o timeout-idle-stream.body -w '%{http_code}' -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"timeout-idle-stream","messages":[],"stream":true}' >timeout-idle-stream.status & timeout_idle_pid=$!
curl -sS -o timeout-keepalive-stream.body -w '%{http_code}' -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"timeout-keepalive-stream","messages":[],"stream":true}' >timeout-keepalive-stream.status & timeout_keepalive_pid=$!
wait "$timeout_headers_pid" || true
wait "$timeout_idle_pid" || true
wait "$timeout_keepalive_pid" || true
[[ $(<timeout-before-headers.status) == 502 ]]
[[ $(jq -r '.error.message' timeout-before-headers.json) == "Provider request timed out" ]]
grep -qi '^x-yabane-error-origin: yabane' timeout-before-headers.headers
[[ $(<timeout-idle-stream.status) == 200 ]]
[[ $(<timeout-keepalive-stream.status) == 200 ]]
timeout_logs=$(admin -f "$base/admin/activity/logs?since=0&limit=1000")
[[ $(printf '%s' "$timeout_logs" | jq '[.[] | select(.model == "timeout-before-headers" and .status == 502 and .failure.stage == "upstream_response" and .failure.category == "timeout")] | length') == 1 ]]
[[ $(printf '%s' "$timeout_logs" | jq '[.[] | select(.model == "timeout-idle-stream" and .status == 502 and .failure.stage == "upstream_stream" and .failure.category == "timeout")] | length') == 1 ]]
[[ $(printf '%s' "$timeout_logs" | jq '[.[] | select(.model == "timeout-keepalive-stream" and .status == 502 and .failure.stage == "upstream_stream" and .failure.category == "timeout")] | length') == 1 ]]
# Cross-protocol adapters let every caller surface use providers with a different native API.
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"anthropic-only\",\"name\":\"Anthropic only\",\"endpoint\":{\"id\":\"messages\",\"api_type\":\"anthropic\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true,\"credential_secret\":\"anthropic\",\"pricing\":{\"models\":{\"endpoint-create-check\":{\"input_per_million\":3,\"output_per_million\":4}}}}}" >/dev/null
[[ $(admin -f "$base/admin/providers" | jq -r 'map(select(.id == "anthropic-only") | (.endpoints[0].pricing.updated_at > 0 and .endpoints[0].pricing.models["endpoint-create-check"].output_per_million == 4)) == [true]') == true ]]
[[ $(admin_status -X PATCH "$base/admin/pricing" -H 'content-type: application/json' -d '{"models":{"claude":{"input_per_million":-1,"output_per_million":2}}}') == 400 ]]
[[ $(admin_status -X PATCH "$base/admin/pricing" -H 'content-type: application/json' -d '{"models":{"claude*-invalid":{"input_per_million":1,"output_per_million":2}}}') == 400 ]]
admin -f -X PATCH "$base/admin/pricing" -H 'content-type: application/json' -d '{"models":{"claude*":{"input_per_million":1,"output_per_million":1.5,"cache_read_per_million":0.5}}}' >/dev/null
[[ $(admin -f "$base/admin/pricing" | jq -r '.updated_at > 0 and .models["claude*"].input_per_million == 1') == true ]]
[[ $(jq -r '.models["claude*"].output_per_million' data/pricing.json) == 1.5 ]]
[[ $(admin_status -X PATCH "$base/admin/pricing/providers/missing" -H 'content-type: application/json' -d '{"models":{}}') == 404 ]]
admin -f -X PATCH "$base/admin/pricing/providers/anthropic-only" -H 'content-type: application/json' -d '{"models":{"claude":{"output_per_million":2}}}' >/dev/null
[[ $(admin -f "$base/admin/providers" | jq -r 'map(select(.id == "anthropic-only") | (.pricing.models.claude.input_per_million == null and .pricing.models.claude.output_per_million == 2)) == [true]') == true ]]
admin -f -X PATCH "$base/admin/pricing/providers/anthropic-only/endpoints/messages" -H 'content-type: application/json' -d '{"models":{"claude":{"cache_read_per_million":0.25}}}' >/dev/null
[[ $(admin -f "$base/admin/providers" | jq -r 'map(select(.id == "anthropic-only") | .endpoints[0].pricing.models.claude.cache_read_per_million == 0.25) == [true]') == true ]]
# A price entered for the name the caller sends covers every destination of one alias,
# while a price for the name Yabane sends still wins field by field.
priced_alias_target='{"provider_id":"anthropic-only","endpoint_id":"messages","credential_id":"default","upstream_model":"alias-sent-one","weight":100,"enabled":true}'
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d "{\"pattern\":\"priced-alias\",\"targets\":[$priced_alias_target]}" >/dev/null
priced_alias_global='{"models":{"claude*":{"input_per_million":1,"output_per_million":1.5,"cache_read_per_million":0.5}},"incoming_models":{"priced-alias":{"input_per_million":3,"output_per_million":6}}}'
admin -f -X PATCH "$base/admin/pricing" -H 'content-type: application/json' -d "$priced_alias_global" >/dev/null
[[ $(admin -f "$base/admin/pricing" | jq -r '.incoming_models["priced-alias"].output_per_million == 6') == true ]]
[[ $(jq -r '.incoming_models["priced-alias"].input_per_million == 3' data/pricing.json) == true ]]
# One pattern cannot mean both names, caller-facing prices belong to Global scope only,
# and a pattern that can never match is rejected instead of being stored.
[[ $(admin_status -X PATCH "$base/admin/pricing" -H 'content-type: application/json' -d '{"models":{"both-names":{"input_per_million":1}},"incoming_models":{"both-names":{"input_per_million":2}}}') == 400 ]]
[[ $(admin_status -X PATCH "$base/admin/pricing" -H 'content-type: application/json' -d '{"models":{},"incoming_models":{" priced-alias":{"input_per_million":1}}}') == 400 ]]
[[ $(admin_status -X PATCH "$base/admin/pricing/providers/anthropic-only" -H 'content-type: application/json' -d '{"models":{},"incoming_models":{"claude":{"input_per_million":1}}}') == 400 ]]
[[ $(admin_status -X PATCH "$base/admin/pricing/providers/anthropic-only/endpoints/messages" -H 'content-type: application/json' -d '{"models":{},"incoming_models":{"claude":{"input_per_million":1}}}') == 400 ]]
[[ $(admin -f "$base/admin/pricing" | jq -r '.models["claude*"].input_per_million == 1 and (.models["both-names"] == null) and (.incoming_models["priced-alias"].input_per_million == 3)') == true ]]
# Both destinations are priced by the same caller-facing rule even though the sent model differs.
priced_alias_request() {
  local headers=$1
  curl -sf -D "$headers" -o /dev/null -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"priced-alias","messages":[{"role":"user","content":"hello"}],"max_completion_tokens":64}'
  grep -i '^x-yabane-request-id:' "$headers" | tr -d '\r' | awk '{print $2}'
}
priced_alias_log() {
  admin -f "$base/admin/activity/logs?since=0&limit=1000" | jq -c --arg id "$1" '.[] | select(.request_id == $id)'
}
first_alias_id=$(priced_alias_request alias-one.headers)
first_alias_log=$(priced_alias_log "$first_alias_id")
[[ $(printf '%s' "$first_alias_log" | jq -r '.upstream_model') == alias-sent-one ]]
[[ $(printf '%s' "$first_alias_log" | jq -r '[.cost_source, ((.cost * 1000000) | round), .pricing_sources.input.name, .pricing_sources.input.scope, .pricing_sources.input.pattern, .pricing_sources.output.name] | join(":")') == "estimated:33:incoming:global:priced-alias:incoming" ]]
admin -f -X PATCH "$base/admin/routes/priced-alias" -H 'content-type: application/json' -d "{\"pattern\":\"priced-alias\",\"targets\":[{\"provider_id\":\"anthropic-only\",\"endpoint_id\":\"messages\",\"credential_id\":\"default\",\"upstream_model\":\"alias-sent-two\",\"weight\":100,\"enabled\":true}]}" >/dev/null
second_alias_log=$(priced_alias_log "$(priced_alias_request alias-two.headers)")
[[ $(printf '%s' "$second_alias_log" | jq -r '[.upstream_model, ((.cost * 1000000) | round), .pricing_sources.input.pattern] | join(":")') == "alias-sent-two:33:priced-alias" ]]
# A narrower rule for the sent name overrides only the fields it states.
admin -f -X PATCH "$base/admin/pricing/providers/anthropic-only" -H 'content-type: application/json' -d '{"models":{"claude":{"output_per_million":2},"alias-sent-two":{"output_per_million":9}}}' >/dev/null
third_alias_log=$(priced_alias_log "$(priced_alias_request alias-three.headers)")
[[ $(printf '%s' "$third_alias_log" | jq -r '[((.cost * 1000000) | round), .pricing_sources.input.name, .pricing_sources.input.scope, .pricing_sources.output.name, .pricing_sources.output.scope, .pricing_sources.output.pattern] | join(":")') == "39:incoming:global:outgoing:provider:alias-sent-two" ]]
admin -f -X PATCH "$base/admin/pricing/providers/anthropic-only" -H 'content-type: application/json' -d '{"models":{"claude":{"output_per_million":2}}}' >/dev/null
# Within one scope the sent name wins as well, and the caller-facing price fills the rest.
admin -f -X PATCH "$base/admin/pricing" -H 'content-type: application/json' -d '{"models":{"claude*":{"input_per_million":1,"output_per_million":1.5,"cache_read_per_million":0.5},"alias-sent-two":{"input_per_million":30}},"incoming_models":{"priced-alias":{"input_per_million":3,"output_per_million":6}}}' >/dev/null
fourth_alias_log=$(priced_alias_log "$(priced_alias_request alias-four.headers)")
[[ $(printf '%s' "$fourth_alias_log" | jq -r '[((.cost * 1000000) | round), .pricing_sources.input.name, .pricing_sources.output.name] | join(":")') == "222:outgoing:incoming" ]]
admin -f -X PATCH "$base/admin/pricing" -H 'content-type: application/json' -d "$priced_alias_global" >/dev/null
# The model analysis groups by the caller's name by default and by the sent model ID on request,
# so one public route alias appears as one row while the models it fans out to stay separable.
alias_incoming=$(admin -f "$base/admin/activity/stats?since=0&buckets=4&model_dimension=incoming")
[[ $(printf '%s' "$alias_incoming" | jq -r '[.by_model[] | select(.name == "priced-alias") | .requests] | add') == 4 ]]
[[ $(printf '%s' "$alias_incoming" | jq -r '[.by_model[] | select(.name == "alias-sent-one" or .name == "alias-sent-two")] | length') == 0 ]]
[[ $(admin -f "$base/admin/activity/stats?since=0&buckets=4" | jq -r '[.by_model[] | select(.name == "priced-alias") | .requests] | add') == 4 ]]
alias_outgoing=$(admin -f "$base/admin/activity/stats?since=0&buckets=4&model_dimension=outgoing")
[[ $(printf '%s' "$alias_outgoing" | jq -r '[.by_model[] | select(.name == "priced-alias")] | length') == 0 ]]
[[ $(printf '%s' "$alias_outgoing" | jq -r '[.by_model[] | select(.name == "alias-sent-one") | .requests] | add') == 1 ]]
[[ $(printf '%s' "$alias_outgoing" | jq -r '[.by_model[] | select(.name == "alias-sent-two") | .requests] | add') == 3 ]]
[[ $(admin_status "$base/admin/activity/stats?since=0&buckets=4&model_dimension=requested") == 400 ]]
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"openai-chat-only\",\"name\":\"OpenAI Chat only\",\"endpoint\":{\"id\":\"chat\",\"api_type\":\"openai_chat_completions\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true,\"credential_secret\":\"convert\"}}" >/dev/null
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"openai-responses-only\",\"name\":\"OpenAI Responses only\",\"endpoint\":{\"id\":\"responses\",\"api_type\":\"openai_responses\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true,\"credential_secret\":\"responses-stream\"}}" >/dev/null
chat_converted=$(curl -sf -D conversion.headers -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'OpenAI-Organization: org-caller' -H 'OpenAI-Project: project-caller' -H 'content-type: application/json' -d '{"model":"anthropic-only/claude","messages":[{"role":"system","content":"Be concise"},{"role":"user","content":"hello"}],"max_completion_tokens":64}')
[[ $(printf '%s' "$chat_converted" | jq -r '.choices[0].message.content') == from-anthropic ]]
grep -qi '^x-yabane-protocol-conversion: anthropic_messages->openai_chat_completions' conversion.headers
! grep -Eqi '^(etag|digest|content-encoding):' conversion.headers
responses_converted=$(curl -sf -X POST "$base/v1/responses" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"anthropic-only/claude","input":"hello","max_output_tokens":64}')
[[ $(printf '%s' "$responses_converted" | jq -r '.output[0].content[0].text') == from-anthropic ]]
messages_converted=$(curl -sf -X POST "$base/v1/messages" -H "Authorization: Bearer $unrestricted_secret" -H 'anthropic-version: 2099-01-01' -H 'anthropic-beta: caller-secret-beta' -H 'content-type: application/json' -d '{"model":"openai-chat-only/gpt","messages":[{"role":"user","content":"hello"}],"max_tokens":64}')
[[ $(printf '%s' "$messages_converted" | jq -r '.content[0].text') == from-openai ]]
messages_via_x_api_key=$(curl -sf -X POST "$base/v1/messages" -H "x-api-key: $unrestricted_secret" -H 'anthropic-version: 2023-06-01' -H 'content-type: application/json' -d '{"model":"openai-chat-only/gpt","messages":[{"role":"user","content":"hello"}],"max_tokens":64}')
[[ $(printf '%s' "$messages_via_x_api_key" | jq -r '.content[0].text') == from-openai ]]
responses_via_chat=$(curl -sf -X POST "$base/v1/responses" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"openai-chat-only/gpt","input":"hello","max_output_tokens":64,"max_tool_calls":3,"prompt_cache_key":"caller-cache","text":{"format":{"type":"json_schema","name":"answer","schema":{"type":"object"}}},"tools":[{"type":"web_search_preview"},{"type":"function","name":"lookup","parameters":{"type":"object"},"strict":true}],"tool_choice":{"type":"function","name":"lookup"}}')
[[ $(printf '%s' "$responses_via_chat" | jq -r '.output[0].content[0].text') == from-openai ]]
chat_via_streaming_responses=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"openai-responses-only/gpt","messages":[{"role":"user","content":"hello"}],"max_tokens":64,"frequency_penalty":1,"response_format":{"type":"json_schema","json_schema":{"name":"answer","schema":{"type":"object"}}},"tools":[{"type":"function","function":{"name":"lookup","parameters":{"type":"object"},"strict":true}}],"tool_choice":{"type":"function","function":{"name":"lookup"}}}')
[[ $(printf '%s' "$chat_via_streaming_responses" | jq -r '.choices[0].message.content') == from-responses-stream ]]
[[ $(status -D conversion-failure.headers -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"openai-responses-only/gpt-failed","messages":[{"role":"user","content":"hello"}]}') == 502 ]]
grep -q 'mock overloaded' response.json
# A re-rendered upstream protocol failure is a message Yabane wrote, so it names Yabane.
grep -qi '^x-yabane-error-origin: yabane' conversion-failure.headers
# The same failure received as a native 200 body stays verbatim, with no origin claimed
# before the bytes are read, and is still recorded by its final semantic status.
[[ $(status -D native-failed.headers -X POST "$base/v1/responses" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"openai-responses-only/gpt-failed","input":[{"role":"user","content":"hi"}]}') == 200 ]]
[[ $(jq -r .status response.json) == "failed" ]]
! grep -qi '^x-yabane-error-origin:' native-failed.headers
grep -qi '^x-yabane-request-id: req-' native-failed.headers
[[ $(admin -f "$base/admin/activity/logs?since=0&limit=1000" | jq '[.[] | select(.model == "openai-responses-only/gpt-failed" and .status == 502 and .failure.stage == "upstream_response" and .failure.category == "protocol_failure")] | length') == 1 ]]
# Yabane-owned response headers: the proxy marks who authored an error body and always
# carries the Activity request ID; an upstream cannot forge either of them.
[[ $(status -D provider-error.headers -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"multi/provider-error","messages":[]}') == 500 ]]
grep -qi '^x-yabane-error-origin: upstream' provider-error.headers
grep -qi '^x-yabane-request-id: req-' provider-error.headers
! grep -qi 'req-forged' provider-error.headers
[[ $(jq -r '.error.message' response.json) == "provider exploded" ]]
[[ $(jq -r '.error.type' response.json) == "server_error" ]]
[[ $(status -D yabane-error.headers -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $scoped_secret" -H 'content-type: application/json' -d '{"model":"denied/model","messages":[]}') == 403 ]]
grep -qi '^x-yabane-error-origin: yabane' yabane-error.headers
grep -qi '^x-yabane-request-id: req-' yabane-error.headers
curl -sS -D correlated.headers -o /dev/null -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"multi/model-a","messages":[]}'
request_id=$(grep -i '^x-yabane-request-id:' correlated.headers | tr -d '\r' | awk '{print $2}')
[[ $request_id == req-* ]]
[[ $(admin -f "$base/admin/activity/logs?since=0&limit=1000" | jq --arg id "$request_id" '[.[] | select(.request_id == $id and .status == 200)] | length') == 1 ]]
stream_failure=$(curl -sN -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"openai-responses-only/gpt-stream-failed","messages":[{"role":"user","content":"hello"}],"stream":true}')
[[ $stream_failure == *'mock stream overloaded'* ]]
document_via_responses=$(curl -sf -X POST "$base/v1/messages" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"openai-responses-only/gpt-document","messages":[{"role":"user","content":[{"type":"document","title":"report.pdf","source":{"type":"url","url":"https://example.com/report.pdf"}},{"type":"text","text":"summarize"}]}],"max_tokens":64}')
[[ $(printf '%s' "$document_via_responses" | jq -r '.content[0].text') == from-responses-stream ]]
stream_converted=$(curl -sfN -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"anthropic-only/claude","messages":[{"role":"user","content":"hello"}],"max_completion_tokens":64,"stream":true}')
[[ $stream_converted == *'from-anthropic-stream'* ]]
[[ $stream_converted == *'data: [DONE]'* ]]
conversion_logs=$(admin -f "$base/admin/activity/logs?since=0&limit=1000")
[[ $(printf '%s' "$conversion_logs" | jq '[.[] | select(.caller_protocol == "openai_chat_completions" and .upstream_protocol == "anthropic_messages")] | length') -ge 2 ]]
[[ $(printf '%s' "$conversion_logs" | jq '[.[] | select(.upstream_protocol == "anthropic_messages" and .finish_reason == "end_turn")] | length') -ge 2 ]]
[[ $(printf '%s' "$conversion_logs" | jq '[.[] | select(.model == "anthropic-only/claude" and .cost_source == "estimated" and .cost == 0.000011)] | length') -ge 2 ]]
[[ $(printf '%s' "$conversion_logs" | jq '[.[] | select(.model == "multi/model-a" and .cost_source == "reported" and .cost == 0.0042)] | length') -ge 1 ]]
[[ $(printf '%s' "$conversion_logs" | jq '[.[] | select(.model == "openai-chat-only/gpt" and .finish_reason == "stop")] | length') -ge 1 ]]
[[ $(printf '%s' "$conversion_logs" | jq '[.[] | select(.model == "openai-responses-only/gpt" and .finish_reason == "completed")] | length') -ge 1 ]]
[[ $(printf '%s' "$conversion_logs" | jq '[.[] | select(.model == "openai-responses-only/gpt-failed" and .status == 502 and .failure.stage == "protocol_conversion" and .failure.category == "invalid_response")] | length') == 1 ]]
[[ $(printf '%s' "$conversion_logs" | jq '[.[] | select(.model == "openai-responses-only/gpt-stream-failed" and .status == 502 and .streaming == true and .failure.stage == "upstream_stream" and .failure.category == "interrupted")] | length') == 1 ]]
[[ $(printf '%s' "$conversion_logs" | jq -r '[.[] | select(.streaming == true and .upstream_streaming == true)] | length') -ge 1 ]]
[[ $(printf '%s' "$conversion_logs" | jq -r '[.[] | select(.streaming == false and .upstream_streaming == false)] | length') -ge 1 ]]
[[ $(printf '%s' "$conversion_logs" | jq '[.[] | select(.model == "anthropic-only/claude" and .gateway_ms != null and .upstream_response_ms != null and .first_byte_ms != null and .generation_ms != null and .latency_ms >= .first_byte_ms)] | length') == 1 ]]
preferred_shared=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"multi/shared","messages":[]}')
[[ $(printf '%s' "$preferred_shared" | jq -r .endpoint) == two ]]
model_a=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"multi/model-a","messages":[]}')
model_b=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"multi/model-b","messages":[]}')
[[ $(printf '%s' "$model_a" | jq -r .endpoint) == one ]]
[[ $(printf '%s' "$model_b" | jq -r .endpoint) == two ]]
[[ $(printf '%s' "$model_a" | jq -r .model) == model-a ]]
admin -f -X PATCH "$base/admin/providers/multi" -H 'content-type: application/json' -d '{"extra_headers":{"x-provider":"yes"},"extra_body":{"extra":"provider"},"defaults_endpoint_ids":["one"]}' >/dev/null
admin -f -X PATCH "$base/admin/providers/multi" -H 'content-type: application/json' -d '{"name":"Renamed without replacing defaults"}' >/dev/null
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "multi") | [.name, .extra_headers["x-provider"], .extra_body.extra, .defaults_endpoint_ids[0]] | join(":")') == Renamed\ without\ replacing\ defaults:yes:provider:one ]]
[[ $(admin_status -X PATCH "$base/admin/providers/multi" -H 'content-type: application/json' -d '{"extra_headers":{"authorization":"unsafe"},"extra_body":{}}') == 400 ]]
[[ $(admin_status -X PATCH "$base/admin/providers/multi" -H 'content-type: application/json' -d '{"extra_headers":{"cookie":"unsafe"},"extra_body":{}}') == 400 ]]
[[ $(admin_status -X PATCH "$base/admin/providers/multi" -H 'content-type: application/json' -d '{"extra_headers":{"chatgpt-account-id":"unsafe"},"extra_body":{}}') == 400 ]]
[[ $(admin_status -X PATCH "$base/admin/providers/multi" -H 'content-type: application/json' -d '{"extra_headers":{"bad header":"unsafe"},"extra_body":{}}') == 400 ]]
# Routes can explicitly target an Endpoint that is configured not to require authentication.
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"keyless\",\"name\":\"Keyless local\",\"endpoint\":{\"id\":\"local\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":false,\"credential_secret\":null}}" >/dev/null
keyless_route_payload='{"pattern":"local-alias","targets":[{"provider_id":"keyless","endpoint_id":"local","credential_id":"","upstream_model":"local-model","weight":100}]}'
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d "$keyless_route_payload" >/dev/null
[[ $(admin -f "$base/admin/routes" | jq -r '.[] | select(.pattern == "local-alias") | .targets[0].credential_id') == "" ]]
keyless_response=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"local-alias","messages":[]}')
[[ $(printf '%s' "$keyless_response" | jq -r .endpoint) == unknown ]]
[[ $(printf '%s' "$keyless_response" | jq -r .model) == local-model ]]
[[ $(admin_status -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"bad-keyless-route","targets":[{"provider_id":"keyless","endpoint_id":"local","credential_id":"invented","upstream_model":"local-model","weight":100}]}') == 400 ]]
# Requiring credentials can be turned on for an Endpoint whose route keeps the Endpoint
# policy, and requests fail visibly with 409 until a credential exists.
admin -f -X PATCH "$base/admin/providers/keyless/endpoints/local" -H 'content-type: application/json' -d "{\"id\":\"local\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true}" >/dev/null
[[ $(admin_status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"local-alias","messages":[]}') == 409 ]]
[[ $(jq -r '.error.message' response.json) == "Endpoint 'local' has no enabled credential" ]]
admin -f -X POST "$base/admin/providers/keyless/credentials" -H 'content-type: application/json' -d '{"endpoint_id":"local","name":"Follow-up key","secret":"keyless-follow-up","weight":100}' >/dev/null
keyless_pool=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"local-alias","messages":[]}')
[[ $(printf '%s' "$keyless_pool" | jq -r .endpoint) == keyless-follow-up ]]
# An Endpoint that does not require credentials rejects one instead of storing an unused secret.
[[ $(admin_status -X POST "$base/admin/providers/allowed/credentials" -H 'content-type: application/json' -d '{"endpoint_id":"openai","name":"Rejected","secret":"rejected","weight":100}') == 400 ]]
# Removing an Endpoint's authentication requirement atomically clears route credential references.
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"auth-switch\",\"name\":\"Authentication switch\",\"endpoint\":{\"id\":\"local\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true,\"credential_secret\":\"switch-secret\"}}" >/dev/null
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"auth-switch-alias","targets":[{"provider_id":"auth-switch","endpoint_id":"local","credential_id":"default","upstream_model":"switch-model","weight":100}]}' >/dev/null
admin -f -X PATCH "$base/admin/providers/auth-switch/endpoints/local" -H 'content-type: application/json' -d "{\"id\":\"local\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":false}" >/dev/null
[[ $(admin -f "$base/admin/routes" | jq -r '.[] | select(.pattern == "auth-switch-alias") | .targets[0].credential_id') == "" ]]
auth_switch_response=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"auth-switch-alias","messages":[]}')
[[ $(printf '%s' "$auth_switch_response" | jq -r .model) == switch-model ]]
route_payload='{"pattern":"friendly-model","targets":[{"provider_id":"multi","endpoint_id":"one","credential_id":"default","upstream_model":"model-a","weight":50},{"provider_id":"multi","endpoint_id":"two","credential_id":"default","upstream_model":"model-b","weight":50}]}'
[[ $(admin_status -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"bad-prefixed-model","targets":[{"provider_id":"multi","endpoint_id":"one","credential_id":"default","upstream_model":"multi/model-a","weight":1}]}') == 400 ]]
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d "$route_payload" >/dev/null
# Existing routes can be edited, including renaming the public pattern and replacing destinations.
admin -f -X PATCH "$base/admin/routes/friendly-model" -H 'content-type: application/json' -d '{"pattern":"friendly-model-edited","targets":[{"provider_id":"multi","endpoint_id":"one","credential_id":"default","upstream_model":"custom-model-not-discovered","weight":100}]}' >/dev/null
[[ $(admin -f "$base/admin/routes" | jq -r '.[] | select(.pattern == "friendly-model-edited") | .targets[0].upstream_model') == custom-model-not-discovered ]]
[[ $(admin_status -X PATCH "$base/admin/routes/missing-route" -H 'content-type: application/json' -d "$route_payload") == 404 ]]
admin -f -X PATCH "$base/admin/routes/friendly-model-edited" -H 'content-type: application/json' -d "$route_payload" >/dev/null
friendly_one=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"friendly-model","messages":[]}')
friendly_two=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"friendly-model","messages":[]}')
[[ $(printf '%s' "$friendly_one" | jq -r .endpoint) == one ]]
[[ $(printf '%s' "$friendly_two" | jq -r .endpoint) == two ]]
[[ $(printf '%s' "$friendly_one" | jq -r .extra) == provider ]]
[[ $(printf '%s' "$friendly_one" | jq -r '.headers["x-provider"]') == yes ]]
[[ $(printf '%s' "$friendly_two" | jq -r .extra) == null ]]
[[ $(printf '%s' "$friendly_two" | jq -r '.headers["x-provider"]') == null ]]
# Activity preserves both the caller's alias and the exact destination model selected by weighted routing.
friendly_activity=$(admin -f "$base/admin/activity/logs?since=0&limit=1000")
[[ $(printf '%s' "$friendly_activity" | jq '[.[] | select(.model == "friendly-model" and .provider == "multi" and .endpoint == "one" and .upstream_model == "model-a")] | length') -ge 1 ]]
[[ $(printf '%s' "$friendly_activity" | jq '[.[] | select(.model == "friendly-model" and .provider == "multi" and .endpoint == "two" and .upstream_model == "model-b")] | length') -ge 1 ]]
[[ $(admin -f "$base/admin/activity/logs/page?since=0&query=model-b&limit=100" | jq '[.data[] | select(.model == "friendly-model" and .upstream_model == "model-b")] | length') -ge 1 ]]
# Runtime disabling preserves Request Defaults configuration but bypasses all of its Hooks.
[[ $(admin_status -X PATCH "$base/admin/extensions/missing" -H 'content-type: application/json' -d '{"enabled":false}') == 404 ]]
disabled_extension=$(admin -f -X PATCH "$base/admin/extensions/request-defaults" -H 'content-type: application/json' -d '{"enabled":false}')
[[ $(printf '%s' "$disabled_extension" | jq -r '.enabled') == false ]]
[[ $(jq -r '.enabled["request-defaults"]' data/extensions.json) == false ]]
without_defaults=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"multi/model-a","messages":[]}')
[[ $(printf '%s' "$without_defaults" | jq -r .extra) == null ]]
[[ $(printf '%s' "$without_defaults" | jq -r '.headers["x-provider"]') == null ]]
admin -f -X PATCH "$base/admin/extensions/request-defaults" -H 'content-type: application/json' -d '{"enabled":true}' >/dev/null
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "multi") | .extra_body.extra') == provider ]]
# Traffic Capture is explicitly scoped and stopped by default. It observes final upstream
# bytes, redacts both Core-managed and configured headers, and stays outside Activity.
capture_expiry=$(($(date +%s) + 600))
[[ $(admin_status -X PATCH "$base/admin/extensions/traffic-capture/status" -H 'content-type: application/json' -d "{\"active\":true,\"remaining\":101,\"expires_at\":$capture_expiry,\"provider_id\":\"multi\",\"endpoint_id\":\"one\",\"model\":\"multi/model-a\",\"body_limit\":1024,\"retention_days\":1,\"redacted_headers\":[]}") == 400 ]]
[[ $(jq -r '.error.message' response.json) == "Capture count must be between 1 and 100" ]]
admin -f -X PATCH "$base/admin/extensions/traffic-capture/status" -H 'content-type: application/json' -d "{\"active\":true,\"remaining\":1,\"expires_at\":$capture_expiry,\"provider_id\":\"multi\",\"endpoint_id\":\"one\",\"model\":\"multi/model-a\",\"body_limit\":1024,\"retention_days\":1,\"redacted_headers\":[\"x-provider\"]}" >/dev/null
capture_response=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"multi/model-a","messages":[{"role":"user","content":"traffic-capture-secret-marker"}]}')
[[ $(printf '%s' "$capture_response" | jq -r .endpoint) == one ]]
capture_id=
for _ in $(seq 1 50); do
  capture_id=$(admin -f "$base/admin/extensions/traffic-capture/captures" | jq -r '.[0].request_id // empty')
  [[ -n "$capture_id" ]] && break
  sleep .02
done
[[ -n "$capture_id" ]]
capture=$(admin -f "$base/admin/extensions/traffic-capture/captures/$capture_id")
[[ $(printf '%s' "$capture" | jq -r '[.status, .outcome, .request_truncated, .response_truncated] | join(":")') == 200:complete:false:false ]]
[[ $(printf '%s' "$capture" | jq -r '.duration_ms | type') == number ]]
[[ $(admin -f "$base/admin/extensions/traffic-capture/captures" | jq -r '.[0].duration_ms | type') == number ]]
[[ $(printf '%s' "$capture" | jq -r '.request_body | implode | fromjson | [.model, .extra, .messages[0].content] | join(":")') == model-a:provider:traffic-capture-secret-marker ]]
[[ $(printf '%s' "$capture" | jq -r '.response_body | implode | fromjson | [.endpoint, .model] | join(":")') == one:model-a ]]
[[ $(printf '%s' "$capture" | jq -r '.request_headers[] | select(.name == "authorization") | .value') == '[REDACTED]' ]]
[[ $(printf '%s' "$capture" | jq -r '.request_headers[] | select(.name == "x-provider") | .value') == '[REDACTED]' ]]
[[ $(printf '%s' "$capture" | jq -r '.response_headers[] | select(.name == "set-cookie") | .value') == '[REDACTED]' ]]
[[ $(admin -f "$base/admin/extensions/traffic-capture/status" | jq -r '[.config.active, .config.remaining, .retained] | join(":")') == false:0:1 ]]
! admin -f "$base/admin/activity/export?since=0" | grep -q 'traffic-capture-secret-marker'
admin -f -X DELETE "$base/admin/extensions/traffic-capture/captures/$capture_id" >/dev/null
[[ $(admin -f "$base/admin/extensions/traffic-capture/captures" | jq length) == 0 ]]
admin -f -X PATCH "$base/admin/extensions/traffic-capture" -H 'content-type: application/json' -d '{"enabled":false}' >/dev/null
[[ $(admin_status -X PATCH "$base/admin/extensions/traffic-capture/status" -H 'content-type: application/json' -d "{\"active\":true,\"remaining\":1,\"expires_at\":$capture_expiry,\"provider_id\":\"multi\",\"endpoint_id\":\"one\",\"model\":\"\",\"body_limit\":1024,\"retention_days\":1,\"redacted_headers\":[]}") == 409 ]]
admin -f -X PATCH "$base/admin/extensions/traffic-capture" -H 'content-type: application/json' -d '{"enabled":true}' >/dev/null
# Active capture must not silently become inert or orphaned.
admin -f -X PATCH "$base/admin/extensions/traffic-capture/status" -H 'content-type: application/json' -d "{\"active\":true,\"remaining\":1,\"expires_at\":$capture_expiry,\"provider_id\":\"multi\",\"endpoint_id\":\"one\",\"model\":\"\",\"body_limit\":1024,\"retention_days\":1,\"redacted_headers\":[]}" >/dev/null
[[ $(admin_status -X PATCH "$base/admin/extensions/traffic-capture" -H 'content-type: application/json' -d '{"enabled":false}') == 409 ]]
[[ $(admin_status -X DELETE "$base/admin/providers/multi/endpoints/one") == 409 ]]
[[ $(admin_status -X DELETE "$base/admin/providers/multi") == 409 ]]
admin -f -X POST "$base/admin/extensions/traffic-capture/stop" >/dev/null
# Request Defaults is an extension-owned policy; Endpoint-level values override Provider defaults inside its own crate.
# Yabane's E2E only confirms that the compiled extension is wired into the Hook pipeline and scoped routing context.
# Disabled route targets remain configured and receive no traffic, enabling an instant A/B cutover.
disabled_route_payload='{"pattern":"friendly-model","targets":[{"provider_id":"multi","endpoint_id":"one","credential_id":"default","upstream_model":"model-a","weight":0,"enabled":false},{"provider_id":"multi","endpoint_id":"two","credential_id":"default","upstream_model":"model-b","weight":100,"enabled":true}]}'
admin -f -X PATCH "$base/admin/routes/friendly-model" -H 'content-type: application/json' -d "$disabled_route_payload" >/dev/null
[[ $(admin -f "$base/admin/routes" | jq -r '.[] | select(.pattern == "friendly-model") | [.targets[].enabled] | join(",")') == false,true ]]
for _ in $(seq 1 4); do
  switched=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"friendly-model","messages":[]}')
  [[ $(printf '%s' "$switched" | jq -r .endpoint) == two ]]
done
[[ $(admin_status -X PATCH "$base/admin/routes/friendly-model" -H 'content-type: application/json' -d '{"pattern":"friendly-model","targets":[{"provider_id":"multi","endpoint_id":"one","credential_id":"default","upstream_model":"model-a","weight":0,"enabled":false},{"provider_id":"multi","endpoint_id":"two","credential_id":"default","upstream_model":"model-b","weight":0,"enabled":false}]}') == 400 ]]
admin -f -X PATCH "$base/admin/routes/friendly-model" -H 'content-type: application/json' -d '{"pattern":"friendly-model","targets":[{"provider_id":"multi","endpoint_id":"one","credential_id":"default","upstream_model":"model-a","weight":0,"enabled":true},{"provider_id":"multi","endpoint_id":"two","credential_id":"default","upstream_model":"model-b","weight":100,"enabled":true}]}' >/dev/null
[[ $(admin -f "$base/admin/routes" | jq -r '.[] | select(.pattern == "friendly-model") | [.targets[0].weight, .targets[0].enabled] | join(",")') == 0,false ]]
[[ $(admin_status -X PATCH "$base/admin/routes/friendly-model" -H 'content-type: application/json' -d '{"pattern":"friendly-model","targets":[{"provider_id":"multi","endpoint_id":"one","credential_id":"default","upstream_model":"model-a","weight":60,"enabled":true},{"provider_id":"multi","endpoint_id":"two","credential_id":"default","upstream_model":"model-b","weight":30,"enabled":true}]}') == 400 ]]
# A key referenced by any retained route target cannot be disabled, including a disabled target kept for cutover.
[[ $(admin_status -X PATCH "$base/admin/providers/multi/endpoints/one/credentials/default" -H 'content-type: application/json' -d '{"enabled":false}') == 409 ]]
# Endpoint identity is part of an upstream-key mutation, because key IDs are only endpoint-local.
admin -f -X POST "$base/admin/providers/multi/credentials" -H 'content-type: application/json' -d '{"endpoint_id":"two","name":"Temporary","secret":"temporary","weight":10}' >/dev/null
[[ $(admin_status -X PATCH "$base/admin/providers/multi/endpoints/one/credentials/temporary" -H 'content-type: application/json' -d '{"enabled":false}') == 404 ]]
admin -f -X PATCH "$base/admin/providers/multi/endpoints/two/traffic" -H 'content-type: application/json' -d '{"weights":[{"credential_id":"default","weight":75},{"credential_id":"temporary","weight":25}]}' >/dev/null
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "multi") | .endpoints[] | select(.id == "two") | [.credentials[] | .weight] | sort | join(",")') == 25,75 ]]
[[ $(admin_status -X PATCH "$base/admin/providers/multi/endpoints/two/traffic" -H 'content-type: application/json' -d '{"weights":[{"credential_id":"default","weight":60},{"credential_id":"temporary","weight":30}]}') == 400 ]]
[[ $(admin_status -X PATCH "$base/admin/providers/multi/endpoints/two/traffic" -H 'content-type: application/json' -d '{"weights":[{"credential_id":"missing","weight":100}]}') == 400 ]]
admin -f -X DELETE "$base/admin/providers/multi/endpoints/two/credentials/temporary" >/dev/null
[[ $(admin_status -X PATCH "$base/admin/providers/multi/credentials/default" -H 'content-type: application/json' -d '{"enabled":false}') == 404 ]]
# Deleting a key also removes global-route destinations that refer to that exact endpoint key.
admin -f -X POST "$base/admin/providers/multi/credentials" -H 'content-type: application/json' -d '{"endpoint_id":"two","name":"Routed temporary","secret":"routed-temporary","weight":10}' >/dev/null
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"temporary-route","targets":[{"provider_id":"multi","endpoint_id":"two","credential_id":"routed-temporary","upstream_model":"model-b","weight":100}]}' >/dev/null
# A route that keeps other destinations has to keep totaling 100% after the deletion,
# otherwise the next start refuses to load the file this instance wrote.
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"temporary-route-shared","targets":[{"provider_id":"multi","endpoint_id":"two","credential_id":"routed-temporary","upstream_model":"model-b","weight":70},{"provider_id":"multi","endpoint_id":"two","credential_id":"default","upstream_model":"model-b","weight":30}]}' >/dev/null
admin -f -X DELETE "$base/admin/providers/multi/endpoints/two/credentials/routed-temporary" >/dev/null
[[ $(admin -f "$base/admin/routes" | jq '[.[] | select(.pattern == "temporary-route")] | length') == 0 ]]
[[ $(admin -f "$base/admin/routes" | jq -c '[.[] | select(.pattern == "temporary-route-shared") | .targets[] | [.credential_id, .weight]]') == '[["default",100]]' ]]
# A credential pool survives quota exhaustion without editing routes by hand: the
# Provider's 429 reaches the caller verbatim, later requests skip that identity, and
# the identity returns only when its cooldown ends or an administrator clears it.
# A policy written in the earlier shape keeps its meaning, so an honored
# Retry-After stays the Provider-first source instead of a fixed duration.
# What a cooldown policy has done is reported for the policy that is enabled, in
# both the number of cooldowns it armed, the delay it used, and the delay the
# Provider's own answer asked for.
cooldown_activity() { admin -f "$base/admin/providers" | jq -r --arg id "$1" '.[] | select(.id == $id) | .endpoints[0].rate_limit_cooldown_activity | [.applied, .skipped, (.last_seconds // -1)] | join(",")'; }
cooldown_reported() { admin -f "$base/admin/providers" | jq -r --arg id "$1" '.[] | select(.id == $id) | .endpoints[0].rate_limit_cooldown_activity | (.last_reported_seconds // -1)'; }
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"pool\",\"name\":\"Credential pool\",\"endpoint\":{\"id\":\"main\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true,\"credential_name\":\"Throttled account\",\"credential_secret\":\"throttled\",\"rate_limit_cooldown\":{\"seconds\":3600,\"honor_retry_after\":true}}}" >/dev/null
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "pool") | .endpoints[0].rate_limit_cooldown | [.seconds, .mode] | join(",")') == 3600,prefer_provider ]]
[[ $(cooldown_activity pool) == 0,0,-1 ]]
[[ $(admin_status -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"bad-cooldown\",\"name\":\"Bad cooldown\",\"endpoint\":{\"id\":\"main\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":false,\"rate_limit_cooldown\":{\"seconds\":2592001,\"mode\":\"fixed\"}}}") == 400 ]]
# A delay source Yabane does not define is refused as the rejected field it is
# instead of being read as one of the sources it does define.
[[ $(admin_status -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"odd-cooldown\",\"name\":\"Odd cooldown\",\"endpoint\":{\"id\":\"main\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":false,\"rate_limit_cooldown\":{\"seconds\":60,\"mode\":\"sometimes\"}}}") == 400 ]]
[[ $(jq -r '.error.message' response.json) == "Rate-limit cooldown delay source must be one of fixed, prefer_provider, provider_only, not 'sometimes'" ]]
admin -f -X POST "$base/admin/providers/pool/credentials" -H 'content-type: application/json' -d '{"endpoint_id":"main","name":"Healthy account","secret":"healthy","weight":100}' >/dev/null
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "pool") | [.endpoints[0].credentials[] | .id] | join(",")') == default,healthy-account ]]
pool_route='{"pattern":"pool-model","targets":[{"provider_id":"pool","endpoint_id":"main","credential_id":"","upstream_model":"pool-model","weight":100}]}'
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d "$pool_route" >/dev/null
[[ $(admin -f "$base/admin/routes" | jq -r '.[] | select(.pattern == "pool-model") | .targets[0].credential_id') == "" ]]
pool_posts_before=$(curl -sS "http://127.0.0.1:$upstream_port/count")
pool_throttled_status=$(curl -sS -D pool-throttled.headers -o pool-throttled.body -w '%{http_code}' -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"pool-model","messages":[]}')
[[ $pool_throttled_status == 429 ]]
# One caller request becomes exactly one Provider request, even when it is rate limited.
[[ $(( $(curl -sS "http://127.0.0.1:$upstream_port/count") - pool_posts_before )) -eq 1 ]]
[[ $(jq -r '.error.message' pool-throttled.body) == "quota exhausted" ]]
[[ $(tr -d '\r' <pool-throttled.headers | awk -F': ' 'tolower($1) == "x-yabane-error-origin" {print $2}') == upstream ]]
[[ $(tr -d '\r' <pool-throttled.headers | awk -F': ' 'tolower($1) == "retry-after" {print $2}') == 120 ]]
pool_cooling=$(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "pool") | .endpoints[0].credentials[] | select(.id == "default") | .cooldown_seconds_remaining')
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "pool") | .endpoints[0].credentials[] | select(.id == "healthy-account") | has("cooldown_seconds_remaining")') == false ]]
[[ $pool_cooling =~ ^[0-9]+$ && $pool_cooling -gt 0 && $pool_cooling -le 120 ]]
# The Provider's own delay is preferred over the configured length, and Activity
# reports which of the two armed the cooldown, next to the number the Provider
# itself asked for.
[[ $(cooldown_activity pool) == 1,0,120 ]]
[[ $(cooldown_reported pool) == 120 ]]
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "pool") | .endpoints[0].rate_limit_cooldown_activity.last_source') == provider ]]
# The credential that exhausted its quota stays out of selection for as many requests
# as the pool receives, so no manual route or credential edit is needed.
for _ in $(seq 1 3); do
  pool_healthy=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"pool-model","messages":[]}')
  [[ $(printf '%s' "$pool_healthy" | jq -r .endpoint) == healthy ]]
done
# Activity explains which identity carried each request without storing any secret.
pool_activity=$(admin -f "$base/admin/activity/logs?since=0&limit=1000")
[[ $(printf '%s' "$pool_activity" | jq '[.[] | select(.model == "pool-model" and .upstream_credential_id == "default" and .status == 429)] | length') -ge 1 ]]
[[ $(printf '%s' "$pool_activity" | jq '[.[] | select(.model == "pool-model" and .upstream_credential_id == "healthy-account" and .status == 200)] | length') -ge 1 ]]
# The record names the identity the way the administrator does, so a rename or a
# deletion cannot turn Activity into a list of internal credential IDs.
[[ $(printf '%s' "$pool_activity" | jq '[.[] | select(.model == "pool-model" and .upstream_credential_id == "default" and .upstream_credential_name == "Throttled account" and .status == 429)] | length') -ge 1 ]]
[[ $(printf '%s' "$pool_activity" | jq '[.[] | select(.model == "pool-model" and .upstream_credential_id == "healthy-account" and .upstream_credential_name == "Healthy account" and .status == 200)] | length') -ge 1 ]]
# Activity states whether the identity that carried the request was itself out of
# the pool, so a rate-limit answer stays attributable after the cooldown expires.
[[ $(printf '%s' "$pool_activity" | jq '[.[] | select(.model == "pool-model" and .upstream_credential_id == "default" and .credential_cooling == false)] | length') -ge 1 ]]
[[ $(printf '%s' "$pool_activity" | jq '[.[] | select(.model == "pool-model" and .upstream_credential_id == "healthy-account") | .credential_cooling] | all(.) == false') == true ]]
# A pinned destination keeps using the identity it names, cooldown or not.
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"pool-pinned","targets":[{"provider_id":"pool","endpoint_id":"main","credential_id":"default","upstream_model":"pool-model","weight":100}]}' >/dev/null
[[ $(admin_status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"pool-pinned","messages":[]}') == 429 ]]
[[ $(jq -r '.error.message' response.json) == "quota exhausted" ]]
[[ $(admin -f "$base/admin/activity/logs?since=0&limit=1000" | jq '[.[] | select(.model == "pool-pinned" and .upstream_credential_id == "default" and .status == 429 and .credential_cooling == true)] | length') -ge 1 ]]
# A destination is validated against the identities of the Endpoint it names.
[[ $(admin_status -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"pool-missing-pin","targets":[{"provider_id":"pool","endpoint_id":"main","credential_id":"missing-account","upstream_model":"pool-model","weight":100}]}') == 400 ]]
[[ $(jq -r '.error.message' response.json) == "Route target credential was not found" ]]
[[ $(admin_status -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"pool-borrowed-pin","targets":[{"provider_id":"multi","endpoint_id":"two","credential_id":"healthy-account","upstream_model":"model-b","weight":100}]}') == 400 ]]
admin -f -X PATCH "$base/admin/providers/pool/endpoints/main/credentials/healthy-account" -H 'content-type: application/json' -d '{"enabled":false}' >/dev/null
[[ $(admin_status -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"pool-disabled-pin","targets":[{"provider_id":"pool","endpoint_id":"main","credential_id":"healthy-account","upstream_model":"pool-model","weight":100}]}') == 400 ]]
[[ $(jq -r '.error.message' response.json) == "Route target credential is disabled" ]]
# A pinned identity cannot be switched off while a destination keeps using it.
[[ $(admin_status -X PATCH "$base/admin/providers/pool/endpoints/main/credentials/default" -H 'content-type: application/json' -d '{"enabled":false}') == 409 ]]
admin -f -X PATCH "$base/admin/providers/pool/endpoints/main/credentials/healthy-account" -H 'content-type: application/json' -d '{"enabled":true}' >/dev/null
# Clearing the cooldown returns the identity to selection immediately.
[[ $(admin_status -X DELETE "$base/admin/providers/pool/endpoints/main/credentials/default/cooldown") == 204 ]]
[[ $(admin -f "$base/admin/providers" | jq '[.[] | select(.id == "pool") | .endpoints[0].credentials[] | has("cooldown_seconds_remaining")] | any') == false ]]
[[ $(admin_status -X DELETE "$base/admin/providers/pool/endpoints/main/credentials/missing/cooldown") == 404 ]]
# Two accounts can be ordered instead of shared: the preferred group carries every
# request while it can serve, and a standby group only takes over once the Provider
# has rate-limited every identity above it.
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"tiered\",\"name\":\"Tiered pool\",\"endpoint\":{\"id\":\"main\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true,\"credential_name\":\"Preferred account\",\"credential_secret\":\"healthy\",\"rate_limit_cooldown\":{\"seconds\":600,\"mode\":\"fixed\"}}}" >/dev/null
admin -f -X POST "$base/admin/providers/tiered/credentials" -H 'content-type: application/json' -d '{"endpoint_id":"main","name":"Standby account","secret":"throttled","weight":100,"priority":2}' >/dev/null
# A credential that names no group joins the group that carries traffic first, and
# a group number that does not name a group at all is refused as the invalid field
# it is.
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "tiered") | [.endpoints[0].credentials[] | "\(.id):\(.priority)"] | join(",")') == default:1,standby-account:2 ]]
[[ $(admin_status -X POST "$base/admin/providers/tiered/credentials" -H 'content-type: application/json' -d '{"endpoint_id":"main","name":"Zero group","secret":"healthy","weight":100,"priority":0}') == 400 ]]
[[ $(jq -r '.error.message' response.json) == "Credential priority must be at least 1" ]]
[[ $(admin_status -X PATCH "$base/admin/providers/tiered/endpoints/main/credentials/default" -H 'content-type: application/json' -d '{"priority":0}') == 400 ]]
# Percentages are read inside one group, so a standby group splits its own 100% and
# the rejection names the group that still has to be adjusted.
[[ $(admin_status -X PATCH "$base/admin/providers/tiered/endpoints/main/traffic" -H 'content-type: application/json' -d '{"weights":[{"credential_id":"default","weight":50},{"credential_id":"standby-account","weight":50}]}') == 400 ]]
[[ $(jq -r '.error.message' response.json) == "Priority 1 traffic percentages must total 100 (currently 50)" ]]
admin -f -X PATCH "$base/admin/providers/tiered/endpoints/main/traffic" -H 'content-type: application/json' -d '{"weights":[{"credential_id":"default","weight":100},{"credential_id":"standby-account","weight":100}]}' >/dev/null
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"tiered-model","targets":[{"provider_id":"tiered","endpoint_id":"main","credential_id":"","upstream_model":"tiered-model","weight":100}]}' >/dev/null
# A standby is not a participant: it carries nothing while the preferred group can
# serve, however many requests arrive and however far the rotation cursor moves.
for _ in $(seq 1 4); do
  tiered_body=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"tiered-model","messages":[]}')
  [[ $(printf '%s' "$tiered_body" | jq -r .endpoint) == healthy ]]
done
# Swapping the groups makes the rate-limited account the preferred one, and the
# same percentages stay valid because each group still totals 100 on its own.
admin -f -X PATCH "$base/admin/providers/tiered/endpoints/main/credentials/default" -H 'content-type: application/json' -d '{"priority":2}' >/dev/null
admin -f -X PATCH "$base/admin/providers/tiered/endpoints/main/credentials/standby-account" -H 'content-type: application/json' -d '{"priority":1}' >/dev/null
[[ $(admin_status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"tiered-model","messages":[]}') == 429 ]]
[[ $(jq -r '.error.message' response.json) == "quota exhausted" ]]
# The request that hit the limit was not rescued: it received the Provider's own
# answer, and only the requests after it use the standby group.
[[ $(admin -f "$base/admin/activity/logs?since=0&limit=1000" | jq '[.[] | select(.model == "tiered-model" and .upstream_credential_id == "standby-account" and .status == 429 and .credential_cooling == false)] | length') -ge 1 ]]
[[ $(cooldown_activity tiered) == 1,0,600 ]]
# A policy that does not read the Provider's delay still reports what the answer
# asked for, so its configured length is never mistaken for the Provider's own
# number.
[[ $(cooldown_reported tiered) == 120 ]]
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "tiered") | .endpoints[0].rate_limit_cooldown_activity.last_source') == fixed ]]
for _ in $(seq 1 3); do
  tiered_body=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"tiered-model","messages":[]}')
  [[ $(printf '%s' "$tiered_body" | jq -r .endpoint) == healthy ]]
done
[[ $(admin -f "$base/admin/activity/logs?since=0&limit=1000" | jq '[.[] | select(.model == "tiered-model" and .upstream_credential_id == "default" and .status == 200 and .credential_cooling == false)] | length') -ge 3 ]]
# The traffic returns to the preferred group as soon as its cooldown is over,
# which is the difference between a standby and a hand-off.
[[ $(admin_status -X DELETE "$base/admin/providers/tiered/endpoints/main/credentials/standby-account/cooldown") == 204 ]]
[[ $(admin_status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"tiered-model","messages":[]}') == 429 ]]
[[ $(jq -r '.error.message' response.json) == "quota exhausted" ]]

# A failover route holds its preferred Provider until every identity behind it is
# rate-limited, then hands the traffic to the next priority group. The request that
# hit the limit still receives the Provider's own answer: nothing in the proxy path
# retries it, and only the requests after it are routed elsewhere.
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"failover-a\",\"name\":\"Failover A\",\"endpoint\":{\"id\":\"main\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true,\"credential_name\":\"Primary account\",\"credential_secret\":\"throttled\",\"rate_limit_cooldown\":{\"seconds\":600,\"mode\":\"fixed\"}}}" >/dev/null
admin -f -X POST "$base/admin/providers/failover-a/credentials" -H 'content-type: application/json' -d '{"endpoint_id":"main","name":"Second account","secret":"throttled","weight":100}' >/dev/null
admin -f -X POST "$base/admin/providers/failover-a/credentials" -H 'content-type: application/json' -d '{"endpoint_id":"main","name":"Third account","secret":"throttled","weight":100}' >/dev/null
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"failover-b\",\"name\":\"Failover B\",\"endpoint\":{\"id\":\"main\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true,\"credential_name\":\"Standby account\",\"credential_secret\":\"two\"}}" >/dev/null
failover_route='{"pattern":"failover-model","mode":"failover","targets":[{"provider_id":"failover-a","endpoint_id":"main","credential_id":"","upstream_model":"failover-model","weight":100,"priority":1},{"provider_id":"failover-b","endpoint_id":"main","credential_id":"","upstream_model":"failover-model","weight":100,"priority":2}]}'
[[ $(admin_status -X POST "$base/admin/routes" -H 'content-type: application/json' -d "$failover_route") == 204 ]]
# Every group carries its own 100%, so a standby destination adds a plan instead of
# taking a share away from the group above it.
[[ $(admin -f "$base/admin/routes" | jq -r '.[] | select(.pattern == "failover-model") | [.mode, .targets[0].priority, .targets[0].state, .targets[1].priority, .targets[1].state] | join(",")') == failover,1,serving,2,standby ]]
failover_posts_before=$(curl -sS "http://127.0.0.1:$upstream_port/count")
[[ $(status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"failover-model","messages":[]}') == 429 ]]
[[ $(jq -r '.error.message' response.json) == "quota exhausted" ]]
# One caller request is one Provider request even when the destination answers with
# a rate limit, so a failover route never pays for a request it did not send.
[[ $(( $(curl -sS "http://127.0.0.1:$upstream_port/count") - failover_posts_before )) -eq 1 ]]
# Every identity has to be rate-limited on its own before a group counts as
# exhausted, so an account that has not answered yet keeps the group preferred.
[[ $(status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"failover-model","messages":[]}') == 429 ]]
[[ $(admin -f "$base/admin/routes" | jq -r '.[] | select(.pattern == "failover-model") | [.targets[0].state, .targets[1].state] | join(",")') == serving,standby ]]
# The request that meets the last usable account is not rescued either: it receives
# the Provider's own rate-limit answer, and only the requests after it are routed
# elsewhere.
[[ $(status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"failover-model","messages":[]}') == 429 ]]
[[ $(admin -f "$base/admin/routes" | jq -r '.[] | select(.pattern == "failover-model") | [.targets[0].state, .targets[1].state] | join(",")') == cooling,serving ]]
failover_switched=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"failover-model","messages":[]}')
[[ $(printf '%s' "$failover_switched" | jq -r .endpoint) == two ]]
# Activity names the group that carried each request and whether a group was left
# behind, so a rate limit stays explainable after the cooldowns expire.
failover_activity=$(admin -f "$base/admin/activity/logs?since=0&limit=1000")
[[ $(printf '%s' "$failover_activity" | jq '[.[] | select(.model == "failover-model" and .provider == "failover-a" and .status == 429 and .route_mode == "failover" and .route_priority == 1 and .route_failover == false)] | length') -ge 3 ]]
[[ $(printf '%s' "$failover_activity" | jq '[.[] | select(.model == "failover-model" and .provider == "failover-b" and .status == 200 and .route_mode == "failover" and .route_priority == 2 and .route_failover == true)] | length') -ge 1 ]]
# A cooldown delays the next attempt instead of retiring the account, so once it is
# over the route prefers its first group again.
for credential in default second-account third-account; do
  [[ $(admin_status -X DELETE "$base/admin/providers/failover-a/endpoints/main/credentials/$credential/cooldown") == 204 ]]
done
[[ $(admin_status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"failover-model","messages":[]}') == 429 ]]
[[ $(admin -f "$base/admin/activity/logs?since=0&limit=1000" | jq '[.[] | select(.model == "failover-model" and .provider == "failover-a" and .route_priority == 1 and .route_failover == false)] | length') -ge 4 ]]
# A destination is left for a rate limit only, never for an identity that is cooling
# down while another identity of the same destination can take the request.
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"failover-mixed\",\"name\":\"Failover mixed\",\"endpoint\":{\"id\":\"main\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true,\"credential_name\":\"Small account\",\"credential_secret\":\"throttled\",\"rate_limit_cooldown\":{\"seconds\":600,\"mode\":\"fixed\"}}}" >/dev/null
admin -f -X POST "$base/admin/providers/failover-mixed/credentials" -H 'content-type: application/json' -d '{"endpoint_id":"main","name":"Main account","secret":"one","weight":99}' >/dev/null
admin -f -X PATCH "$base/admin/providers/failover-mixed/endpoints/main/credentials/default" -H 'content-type: application/json' -d '{"weight":1}' >/dev/null
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"failover-mixed","mode":"failover","targets":[{"provider_id":"failover-mixed","endpoint_id":"main","credential_id":"","upstream_model":"failover-mixed","weight":100,"priority":1},{"provider_id":"failover-b","endpoint_id":"main","credential_id":"","upstream_model":"failover-mixed","weight":100,"priority":2}]}' >/dev/null
[[ $(status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"failover-mixed","messages":[]}') == 429 ]]
for _ in 1 2; do
  failover_mixed_body=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"failover-mixed","messages":[]}')
  [[ $(printf '%s' "$failover_mixed_body" | jq -r .endpoint) == one ]]
done
[[ $(admin -f "$base/admin/routes" | jq -r '.[] | select(.pattern == "failover-mixed") | [.targets[0].state, .targets[1].state] | join(",")') == serving,standby ]]
[[ $(admin -f "$base/admin/activity/logs?since=0&limit=1000" | jq '[.[] | select(.model == "failover-mixed" and .provider == "failover-mixed" and .status == 200 and .route_priority == 1 and .route_failover == false)] | length') -ge 2 ]]
# A destination that pins an identity is judged by that identity alone: while the
# pinned account is cooling down the route uses the next group instead of quietly
# answering with another account of the same Endpoint.
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"failover-pinned","mode":"failover","targets":[{"provider_id":"failover-a","endpoint_id":"main","credential_id":"default","upstream_model":"failover-pinned","weight":100,"priority":1},{"provider_id":"failover-b","endpoint_id":"main","credential_id":"","upstream_model":"failover-pinned","weight":100,"priority":2}]}' >/dev/null
[[ $(admin -f "$base/admin/routes" | jq -r '.[] | select(.pattern == "failover-pinned") | [.targets[0].state, .targets[1].state] | join(",")') == cooling,serving ]]
failover_pinned=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"failover-pinned","messages":[]}')
[[ $(printf '%s' "$failover_pinned" | jq -r .endpoint) == two ]]
[[ $(admin -f "$base/admin/activity/logs?since=0&limit=1000" | jq '[.[] | select(.model == "failover-pinned" and .provider == "failover-b" and .route_priority == 2 and .route_failover == true)] | length') -ge 1 ]]
# A weighted route keeps the meaning it always had: a share is a share, so a
# destination whose identities are all cooling down keeps receiving its own portion
# instead of quietly moving it to the other one.
weighted_payload='{"pattern":"weighted-model","targets":[{"provider_id":"failover-a","endpoint_id":"main","credential_id":"","upstream_model":"weighted-model","weight":50},{"provider_id":"failover-b","endpoint_id":"main","credential_id":"","upstream_model":"weighted-model","weight":50}]}'
[[ $(admin_status -X POST "$base/admin/routes" -H 'content-type: application/json' -d "$weighted_payload") == 204 ]]
for _ in 1 2; do
  [[ $(status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"weighted-model","messages":[]}') == 429 ]]
  weighted_healthy=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"weighted-model","messages":[]}')
  [[ $(printf '%s' "$weighted_healthy" | jq -r .endpoint) == two ]]
done
# When every destination is cooling down the route still uses the highest-priority
# group, so the Provider's own answer reaches the caller instead of an invented
# gateway failure.
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"failover-c\",\"name\":\"Failover C\",\"endpoint\":{\"id\":\"main\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true,\"credential_secret\":\"throttled\",\"rate_limit_cooldown\":{\"seconds\":600,\"mode\":\"fixed\"}}}" >/dev/null
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"failover-dry","mode":"failover","targets":[{"provider_id":"failover-a","endpoint_id":"main","credential_id":"","upstream_model":"failover-dry","weight":100,"priority":1},{"provider_id":"failover-c","endpoint_id":"main","credential_id":"","upstream_model":"failover-dry","weight":100,"priority":2}]}' >/dev/null
[[ $(admin_status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"failover-dry","messages":[]}') == 429 ]]
[[ $(admin_status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"failover-dry","messages":[]}') == 429 ]]
failover_dry_activity=$(admin -f "$base/admin/activity/logs?since=0&limit=1000")
[[ $(printf '%s' "$failover_dry_activity" | jq '[.[] | select(.model == "failover-dry" and .provider == "failover-c" and .status == 429 and .route_priority == 2 and .route_failover == true)] | length') -ge 1 ]]
[[ $(printf '%s' "$failover_dry_activity" | jq '[.[] | select(.model == "failover-dry" and .provider == "failover-a" and .status == 429 and .route_priority == 1 and .route_failover == false and .credential_cooling == true)] | length') -ge 1 ]]
# A destination that cannot serve because of its configuration is not exhaustion,
# so a standby group never hides it and the request fails on it as it always did.
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"failover-broken\",\"name\":\"Failover broken\",\"endpoint\":{\"id\":\"main\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true,\"credential_secret\":\"one\"}}" >/dev/null
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"failover-broken","mode":"failover","targets":[{"provider_id":"failover-broken","endpoint_id":"main","credential_id":"","upstream_model":"failover-broken","weight":100,"priority":1},{"provider_id":"failover-b","endpoint_id":"main","credential_id":"","upstream_model":"failover-broken","weight":100,"priority":2}]}' >/dev/null
admin -f -X PATCH "$base/admin/providers/failover-broken/endpoints/main/credentials/default" -H 'content-type: application/json' -d '{"enabled":false}' >/dev/null
[[ $(admin -f "$base/admin/routes" | jq -r '.[] | select(.pattern == "failover-broken") | [.targets[0].state, .targets[1].state] | join(",")') == unusable,standby ]]
[[ $(status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"failover-broken","messages":[]}') == 409 ]]
[[ $(jq -r '.error.message' response.json) == "Endpoint 'main' has no enabled credential" ]]
# A failover route is validated in its own mode's terms.
[[ $(admin_status -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"failover-short","mode":"failover","targets":[{"provider_id":"failover-b","endpoint_id":"main","credential_id":"","upstream_model":"failover-short","weight":50,"priority":1}]}') == 400 ]]
[[ $(jq -r '.error.message' response.json) == "Every priority group's enabled destinations must total 100%, and at least one destination must be enabled" ]]
[[ $(admin_status -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"failover-zero","mode":"failover","targets":[{"provider_id":"failover-b","endpoint_id":"main","credential_id":"","upstream_model":"failover-zero","weight":100,"priority":0}]}') == 400 ]]
[[ $(jq -r '.error.message' response.json) == "Route destination priority must be at least 1" ]]
[[ $(admin_status -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"failover-weighted-total","targets":[{"provider_id":"failover-b","endpoint_id":"main","credential_id":"","upstream_model":"failover-weighted-total","weight":100,"priority":1},{"provider_id":"failover-c","endpoint_id":"main","credential_id":"","upstream_model":"failover-weighted-total","weight":100,"priority":2}]}') == 400 ]]
[[ $(jq -r '.error.message' response.json) == "Enabled route target traffic percentages must total 100" ]]
# The published contract states the mode, the priority a failover destination
# carries, and the selection facts an Activity record exposes.
[[ $(curl -fsS "$base/openapi.json" | jq -r '.paths["/admin/routes"].post.requestBody.content["application/json"].schema.properties.mode.enum | join(",")') == weighted,failover ]]
[[ $(curl -fsS "$base/openapi.json" | jq -r '.paths["/admin/routes/{pattern}"].patch.requestBody.content["application/json"].schema.properties.targets.items.properties.priority.minimum') == 1 ]]
[[ $(curl -fsS "$base/openapi.json" | jq -r '.components.schemas.RequestLog.properties.route_mode.enum | join(",")') == weighted,failover ]]

# When every pool member is cooling down Yabane still sends the request, so the
# Provider's own answer reaches the caller instead of an invented gateway failure.
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"solo-pool\",\"name\":\"Solo pool\",\"endpoint\":{\"id\":\"main\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true,\"credential_secret\":\"throttled\",\"rate_limit_cooldown\":{\"seconds\":600,\"mode\":\"fixed\"}}}" >/dev/null
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"solo-model","targets":[{"provider_id":"solo-pool","endpoint_id":"main","credential_id":"","upstream_model":"solo-model","weight":100}]}' >/dev/null
[[ $(admin_status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"solo-model","messages":[]}') == 429 ]]
# A fixed policy uses its own length and ignores the delay the Provider reports.
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "solo-pool") | .endpoints[0].credentials[0].cooldown_seconds_remaining') == 600 ]]
[[ $(cooldown_activity solo-pool) == 1,0,600 ]]
[[ $(admin_status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"solo-model","messages":[]}') == 429 ]]
[[ $(jq -r '.error.type' response.json) == rate_limit_error ]]
grep -q 'every credential is cooling down' server.log
# An exhausted pool serves the Provider's answer from a cooling identity, and
# Activity records that this is what happened instead of presenting it as healthy.
[[ $(admin -f "$base/admin/activity/logs?since=0&limit=1000" | jq '[.[] | select(.model == "solo-model" and .status == 429 and .credential_cooling == true)] | length') -ge 1 ]]
[[ $(admin -f "$base/admin/activity/logs?since=0&limit=1000" | jq '[.[] | select(.model == "solo-model" and .status == 429 and .credential_cooling == false)] | length') -ge 1 ]]
# A policy that takes its length from the Provider alone arms nothing when the
# Provider reports no usable delay, and the Endpoint reports that nothing was
# armed instead of leaving a policy that can look configured but be dead.
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"header-only\",\"name\":\"Header only\",\"endpoint\":{\"id\":\"main\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true,\"credential_secret\":\"throttled-silent\",\"rate_limit_cooldown\":{\"seconds\":3600,\"mode\":\"provider_only\"}}}" >/dev/null
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"header-only-model","targets":[{"provider_id":"header-only","endpoint_id":"main","credential_id":"","upstream_model":"header-only-model","weight":100}]}' >/dev/null
[[ $(admin_status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"header-only-model","messages":[]}') == 429 ]]
[[ $(jq -r '.error.message' response.json) == "quota exhausted" ]]
[[ $(admin -f "$base/admin/providers" | jq '[.[] | select(.id == "header-only") | .endpoints[0].credentials[] | has("cooldown_seconds_remaining")] | any') == false ]]
[[ $(cooldown_activity header-only) == 0,1,-1 ]]
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "header-only") | .endpoints[0].rate_limit_cooldown_activity | [has("last_applied_at"), has("last_reported_seconds"), (.last_observed_at > 0)] | join(",")') == false,false,true ]]
# A Provider-first policy that meets the same silent answer falls back to the
# configured maximum, and the report keeps that fallback distinct from a delay
# the Provider actually supplied.
admin -f -X PATCH "$base/admin/providers/header-only/endpoints/main" -H 'content-type: application/json' -d "{\"id\":\"main\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"socks5_proxy\":null,\"requires_credential\":true,\"rate_limit_cooldown\":{\"seconds\":3600,\"mode\":\"prefer_provider\"}}" >/dev/null
[[ $(admin_status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"header-only-model","messages":[]}') == 429 ]]
[[ $(cooldown_activity header-only) == 1,1,3600 ]]
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "header-only") | .endpoints[0].rate_limit_cooldown_activity.last_source') == fallback ]]
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "header-only") | .endpoints[0].rate_limit_cooldown_activity | has("last_reported_seconds")') == false ]]
# The same source does follow a delay the Provider reports, capped by the
# configured length the administrator accepted.
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"header-delay\",\"name\":\"Header delay\",\"endpoint\":{\"id\":\"main\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true,\"credential_secret\":\"throttled\",\"rate_limit_cooldown\":{\"seconds\":60,\"mode\":\"provider_only\"}}}" >/dev/null
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"header-delay-model","targets":[{"provider_id":"header-delay","endpoint_id":"main","credential_id":"","upstream_model":"header-delay-model","weight":100}]}' >/dev/null
[[ $(admin_status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"header-delay-model","messages":[]}') == 429 ]]
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "header-delay") | .endpoints[0].credentials[0].cooldown_seconds_remaining') == 60 ]]
[[ $(cooldown_activity header-delay) == 1,0,60 ]]
# The Provider asked for longer than the configured length, so the ceiling held it
# down while the report keeps the number the Provider itself asked for.
[[ $(cooldown_reported header-delay) == 120 ]]
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "header-delay") | .endpoints[0].rate_limit_cooldown_activity.last_source') == capped ]]
# The ceiling holds when the preferred source reports a longer delay than the
# configured length, so a cooldown never outlasts what was accepted.
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"prefer-cap\",\"name\":\"Prefer cap\",\"endpoint\":{\"id\":\"main\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true,\"credential_secret\":\"throttled\",\"rate_limit_cooldown\":{\"seconds\":60,\"mode\":\"prefer_provider\"}}}" >/dev/null
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"prefer-cap-model","targets":[{"provider_id":"prefer-cap","endpoint_id":"main","credential_id":"","upstream_model":"prefer-cap-model","weight":100}]}' >/dev/null
[[ $(admin_status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"prefer-cap-model","messages":[]}') == 429 ]]
[[ $(cooldown_activity prefer-cap) == 1,0,60 ]]
[[ $(cooldown_reported prefer-cap) == 120 ]]
# Without an explicit policy a 429 only reaches the caller: Yabane never infers exhaustion.
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"no-cooldown\",\"name\":\"No cooldown\",\"endpoint\":{\"id\":\"main\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true,\"credential_secret\":\"throttled\"}}" >/dev/null
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "no-cooldown") | .endpoints[0].rate_limit_cooldown | [.seconds, .mode] | join(",")') == 0,fixed ]]
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"no-cooldown-model","targets":[{"provider_id":"no-cooldown","endpoint_id":"main","credential_id":"","upstream_model":"no-cooldown-model","weight":100}]}' >/dev/null
[[ $(admin_status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"no-cooldown-model","messages":[]}') == 429 ]]
[[ $(admin -f "$base/admin/providers" | jq '[.[] | select(.id == "no-cooldown") | .endpoints[0].credentials[] | has("cooldown_seconds_remaining")] | any') == false ]]
# A policy that is not enabled observes nothing, so the console does not present
# counters for behavior the Endpoint never applies.
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "no-cooldown") | .endpoints[0] | has("rate_limit_cooldown_activity")') == false ]]
# Runtime health follows the Endpoint it was observed on: renaming an Endpoint
# clears its cooldown instead of leaving a key that another Endpoint could inherit.
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"restart-pool\",\"name\":\"Restart pool\",\"endpoint\":{\"id\":\"main\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"requires_credential\":true,\"credential_secret\":\"throttled\",\"rate_limit_cooldown\":{\"seconds\":3600,\"mode\":\"fixed\"}}}" >/dev/null
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"restart-model","targets":[{"provider_id":"restart-pool","endpoint_id":"main","credential_id":"","upstream_model":"restart-model","weight":100}]}' >/dev/null
[[ $(admin_status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"restart-model","messages":[]}') == 429 ]]
restart_cooling() { admin -f "$base/admin/providers" | jq --arg id restart-pool '[.[] | select(.id == $id) | .endpoints[0].credentials[] | has("cooldown_seconds_remaining")] | any'; }
[[ $(restart_cooling) == true ]]
admin -f -X PATCH "$base/admin/providers/restart-pool/endpoints/main" -H 'content-type: application/json' -d "{\"id\":\"rotating\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"socks5_proxy\":null,\"requires_credential\":true,\"rate_limit_cooldown\":{\"seconds\":3600,\"mode\":\"fixed\"}}" >/dev/null
[[ $(restart_cooling) == false ]]
# Renaming the Endpoint also forgets what its policy had observed, because that
# history belongs to the Endpoint it was observed on.
[[ $(cooldown_activity restart-pool) == 0,0,-1 ]]
[[ $(admin -f "$base/admin/routes" | jq -r '.[] | select(.pattern == "restart-model") | .targets[0].endpoint_id') == rotating ]]
[[ $(admin_status -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"restart-model","messages":[]}') == 429 ]]
[[ $(restart_cooling) == true ]]
[[ $(cooldown_activity restart-pool) == 1,0,3600 ]]
# Converting an Endpoint into a subscription Endpoint is rejected instead of guessing.
[[ $(admin_status -X POST "$base/admin/providers/multi/endpoints" -H 'content-type: application/json' -d "{\"id\":\"codex\",\"api_type\":\"openai_codex\",\"base_url\":\"https://chatgpt.com/backend-api\",\"requires_credential\":true,\"credential_secret\":\"secret\"}") == 400 ]]

# Explicit cost refresh recalculates estimated values, fills missing values, and preserves
# both upstream-reported costs and legacy costs without cost_source.
admin -f -X PATCH "$base/admin/pricing/providers/multi" -H 'content-type: application/json' -d '{"models":{"model-a":{"input_per_million":1,"output_per_million":2}}}' >/dev/null
cost_refresh_at=$(date +%s)
cost_refresh_payload=$(jq -cn --argjson at "$cost_refresh_at" '{format:"yabane-activity",version:1,instance_id:"cost-refresh-test",records:[
  {timestamp:$at,request_id:"req-cost-estimated",path:"/v1/chat/completions",model:"multi/model-a",upstream_model:"model-a",provider:"multi",endpoint:"one",status:200,latency_ms:1,input_tokens:1000,output_tokens:1000,cached_tokens:0,cost:9,cost_source:"estimated",streaming:false},
  {timestamp:$at,request_id:"req-cost-missing",path:"/v1/chat/completions",model:"multi/model-a",upstream_model:"model-a",provider:"multi",endpoint:"one",status:200,latency_ms:1,input_tokens:1000,output_tokens:1000,cached_tokens:0,cost:null,streaming:false},
  {timestamp:$at,request_id:"req-cost-reported",path:"/v1/chat/completions",model:"multi/model-a",upstream_model:"model-a",provider:"multi",endpoint:"one",status:200,latency_ms:1,input_tokens:1000,output_tokens:1000,cached_tokens:0,cost:7,cost_source:"reported",streaming:false},
  {timestamp:$at,request_id:"req-cost-legacy",path:"/v1/chat/completions",model:"multi/model-a",upstream_model:"model-a",provider:"multi",endpoint:"one",status:200,latency_ms:1,input_tokens:1000,output_tokens:1000,cached_tokens:0,cost:8,streaming:false},
  {timestamp:$at,request_id:"req-cost-alias",path:"/v1/messages",model:"priced-alias",provider:"anthropic-only",endpoint:"messages",status:200,latency_ms:1,input_tokens:1000,output_tokens:0,cached_tokens:0,cost:null,streaming:false}
]}')
[[ $(admin -f -X POST "$base/admin/activity/import" -H 'content-type: application/json' -d "$cost_refresh_payload" | jq -r .imported) == 5 ]]
cost_collision_payload=$(jq -cn --argjson at "$cost_refresh_at" '{format:"yabane-activity",version:1,instance_id:"cost-refresh-collision",records:[
  {timestamp:$at,request_id:"req-cost-estimated",path:"/v1/chat/completions",model:"multi/model-a",upstream_model:"model-a",provider:"multi",endpoint:"one",status:200,latency_ms:1,input_tokens:1000,output_tokens:1000,cached_tokens:0,cost:11,cost_source:"estimated",streaming:false}
]}')
[[ $(admin -f -X POST "$base/admin/activity/import" -H 'content-type: application/json' -d "$cost_collision_payload" | jq -r .imported) == 1 ]]
cost_recalculated=$(admin -f -X POST "$base/admin/activity/recalculate-costs" -H 'content-type: application/json' -d '{"request_id":"req-cost-estimated","source_instance_id":"cost-refresh-test"}')
[[ $(printf '%s' "$cost_recalculated" | jq -r '[.updated,.filled,.recalculated,.reported_preserved] | join(":")') == 1:0:1:0 ]]
# A record without a Provider model ID is still priced by the name the caller sent.
cost_alias_filled=$(admin -f -X POST "$base/admin/activity/recalculate-costs" -H 'content-type: application/json' -d '{"request_id":"req-cost-alias","source_instance_id":"cost-refresh-test"}')
[[ $(printf '%s' "$cost_alias_filled" | jq -r '[.updated,.filled,.skipped_missing_route] | join(":")') == 1:1:0 ]]
[[ $(admin -f "$base/admin/activity/logs?since=0&limit=1000" | jq -r 'any(.[]; .request_id == "req-cost-alias" and .source_instance_id == "cost-refresh-test" and .upstream_model == null and .cost == 0.003 and .cost_source == "estimated" and .pricing_sources.input.name == "incoming" and .pricing_sources.input.scope == "global" and .pricing_sources.input.pattern == "priced-alias")') == true ]]
# A record without a Provider model ID stays visible, grouped on its own under the sent-model view.
[[ $(admin -f "$base/admin/activity/stats?since=0&buckets=4&model_dimension=outgoing" | jq -r '[.by_model[] | select(.name == "") | .requests] | add') == 1 ]]
[[ $(admin -f "$base/admin/activity/stats?since=0&buckets=4&model_dimension=incoming" | jq -r '[.by_model[] | select(.name == "priced-alias") | .requests] | add') == 5 ]]
cost_filled=$(admin -f -X POST "$base/admin/activity/recalculate-costs" -H 'content-type: application/json' -d '{"request_id":"req-cost-missing","source_instance_id":"cost-refresh-test"}')
[[ $(printf '%s' "$cost_filled" | jq -r '[.updated,.filled,.recalculated] | join(":")') == 1:1:0 ]]
[[ $(admin -f -X POST "$base/admin/activity/recalculate-costs" -H 'content-type: application/json' -d '{"request_id":"req-cost-reported","source_instance_id":"cost-refresh-test"}' | jq -r '[.updated,.reported_preserved] | join(":")') == 0:1 ]]
[[ $(admin -f -X POST "$base/admin/activity/recalculate-costs" -H 'content-type: application/json' -d '{"request_id":"req-cost-legacy","source_instance_id":"cost-refresh-test"}' | jq -r '[.updated,.reported_preserved] | join(":")') == 0:1 ]]
refreshed_cost_logs=$(admin -f "$base/admin/activity/logs?since=0&limit=1000")
[[ $(printf '%s' "$refreshed_cost_logs" | jq -r 'any(.[]; .request_id == "req-cost-estimated" and .source_instance_id == "cost-refresh-test" and .cost == 0.003 and .cost_source == "estimated")') == true ]]
[[ $(printf '%s' "$refreshed_cost_logs" | jq -r 'any(.[]; .request_id == "req-cost-estimated" and .source_instance_id == "cost-refresh-collision" and .cost == 11 and .cost_source == "estimated")') == true ]]
[[ $(printf '%s' "$refreshed_cost_logs" | jq -r 'any(.[]; .request_id == "req-cost-missing" and .source_instance_id == "cost-refresh-test" and .cost == 0.003 and .cost_source == "estimated")') == true ]]
[[ $(printf '%s' "$refreshed_cost_logs" | jq -r 'any(.[]; .request_id == "req-cost-reported" and .source_instance_id == "cost-refresh-test" and .cost == 7 and .cost_source == "reported")') == true ]]
[[ $(printf '%s' "$refreshed_cost_logs" | jq -r 'any(.[]; .request_id == "req-cost-legacy" and .source_instance_id == "cost-refresh-test" and .cost == 8 and .cost_source == null)') == true ]]
admin -f -X PATCH "$base/admin/pricing/providers/multi" -H 'content-type: application/json' -d '{"models":{"model-a":{"input_per_million":2,"output_per_million":4}}}' >/dev/null
[[ $(admin -f -X POST "$base/admin/activity/recalculate-costs" -H 'content-type: application/json' -d '{"request_id":"req-cost-estimated","source_instance_id":"cost-refresh-test"}' | jq -r '[.updated,.recalculated] | join(":")') == 1:1 ]]
[[ $(admin -f "$base/admin/activity/logs?since=0&limit=1000" | jq -r 'any(.[]; .request_id == "req-cost-estimated" and .source_instance_id == "cost-refresh-test" and .cost == 0.006 and .cost_source == "estimated")') == true ]]
[[ $(curl -fsS "$base/openapi.json" | jq -r '.paths["/admin/activity/recalculate-costs"].post.responses | has("500")') == true ]]
# Deleting an endpoint removes its keys, discovery availability, and exact route destinations.
admin -f -X POST "$base/admin/providers/multi/credentials" -H 'content-type: application/json' -d '{"endpoint_id":"two","name":"Endpoint deletion route","secret":"endpoint-deletion-route","weight":10}' >/dev/null
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"endpoint-deletion-route","targets":[{"provider_id":"multi","endpoint_id":"two","credential_id":"endpoint-deletion-route","upstream_model":"model-b","weight":100}]}' >/dev/null
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"endpoint-deletion-shared","targets":[{"provider_id":"multi","endpoint_id":"two","credential_id":"endpoint-deletion-route","upstream_model":"model-b","weight":70},{"provider_id":"multi","endpoint_id":"one","credential_id":"default","upstream_model":"model-a","weight":30}]}' >/dev/null
admin -f -X PATCH "$base/admin/extensions/traffic-capture/status" -H 'content-type: application/json' -d '{"active":false,"remaining":0,"expires_at":null,"provider_id":"multi","endpoint_id":"two","model":"","body_limit":1024,"retention_days":1,"redacted_headers":[]}' >/dev/null
admin -f -X PATCH "$base/admin/pricing/providers/multi/endpoints/two" -H 'content-type: application/json' -d '{"models":{"model-b*":{"input_per_million":0.2,"output_per_million":0.8}}}' >/dev/null
admin -f -X DELETE "$base/admin/providers/multi/endpoints/two" >/dev/null
[[ $(admin -f "$base/admin/providers" | jq '[.[] | select(.id == "multi") | .endpoints[] | select(.id == "two")] | length') == 0 ]]
[[ $(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "multi") | has("model_endpoints") and (.model_endpoints | has("model-b") | not)') == true ]]
[[ $(admin -f "$base/admin/routes" | jq '[.[] | select(.pattern == "endpoint-deletion-route")] | length') == 0 ]]
[[ $(admin -f "$base/admin/routes" | jq -c '[.[] | select(.pattern == "endpoint-deletion-shared") | .targets[] | [.endpoint_id, .weight]]') == '[["one",100]]' ]]
[[ $(admin -f "$base/admin/extensions/traffic-capture/status" | jq -r '[.config.provider_id, .config.endpoint_id] | join(":")') == : ]]
[[ $(admin_status -X PATCH "$base/admin/pricing/providers/multi/endpoints/two" -H 'content-type: application/json' -d '{"models":{}}') == 404 ]]
[[ $(jq '[.[] | select(.id == "multi") | .endpoints[] | select(.id == "two") | .pricing] | length' data/providers.json) == 0 ]]
[[ $(admin_status -X DELETE "$base/admin/providers/multi/endpoints/missing") == 404 ]]
# Deleting a Provider removes every route destination that refers to it.
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d '{"pattern":"provider-deletion-route","targets":[{"provider_id":"multi","endpoint_id":"one","credential_id":"default","upstream_model":"model-a","weight":100}]}' >/dev/null
denied_endpoint=$(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "denied") | .endpoints[0].id')
allowed_endpoint=$(admin -f "$base/admin/providers" | jq -r '.[] | select(.id == "allowed") | .endpoints[0].id')
admin -f -X POST "$base/admin/routes" -H 'content-type: application/json' -d "{\"pattern\":\"provider-deletion-shared\",\"targets\":[{\"provider_id\":\"allowed\",\"endpoint_id\":\"$allowed_endpoint\",\"credential_id\":\"\",\"upstream_model\":\"model-a\",\"weight\":70},{\"provider_id\":\"denied\",\"endpoint_id\":\"$denied_endpoint\",\"credential_id\":\"\",\"upstream_model\":\"model-b\",\"weight\":30}]}" >/dev/null
admin -f -X PATCH "$base/admin/pricing/providers/multi" -H 'content-type: application/json' -d '{"models":{"model-a*":{"input_per_million":0.3,"output_per_million":0.9}}}' >/dev/null
admin -f -X DELETE "$base/admin/providers/denied" >/dev/null
admin -f -X DELETE "$base/admin/providers/multi" >/dev/null
[[ $(admin -f "$base/admin/routes" | jq '[.[] | select(.pattern == "provider-deletion-route")] | length') == 0 ]]
[[ $(admin -f "$base/admin/routes" | jq -c '[.[] | select(.pattern == "provider-deletion-shared") | .targets[] | [.provider_id, .weight]]') == '[["allowed",100]]' ]]
# Every route on disk still describes how one request splits across the destinations
# that exist, so deleting a Provider, Endpoint, or key cannot leave a file that fails
# to load after a restart. A failover route gives every priority group its own split,
# so a standby group may add to more than 100% across the whole route.
[[ -z $(jq -r '.[]
| select(
    if .mode == "failover" then
      ([.targets[] | select(.enabled and .weight > 0)] | group_by(.priority)) as $groups
      | ($groups | length == 0) or ($groups | any(map(.weight) | add != 100))
    else
      (.targets | map(.weight) | add) != 100
    end
  )
| .pattern' data/routes.json) ]]
[[ $(admin_status -X PATCH "$base/admin/pricing/providers/multi" -H 'content-type: application/json' -d '{"models":{}}') == 404 ]]
[[ $(jq '[.[] | select(.id == "multi") | .pricing] | length' data/providers.json) == 0 ]]
[[ $(admin -f "$base/admin/pricing" | jq -r '.models["claude*"].input_per_million == 1') == true ]]
# Deletion cannot turn an exact Provider scope into the empty-list "all Providers" meaning.
# Keys scoped only to the deleted Provider are revoked, while multi-Provider scopes retain
# their remaining allowlist entries.
[[ $(admin -f "$base/admin/auth" | jq --arg id "$model_scoped_id" '[.api_keys[] | select(.id == $id)] | length') == 0 ]]
[[ $(status "$base/v1/models" -H "Authorization: Bearer $model_scoped_secret") == 401 ]]
[[ $(admin -f "$base/admin/auth" | jq -r --arg id "$multi_provider_scoped_id" '.api_keys[] | select(.id == $id) | .provider_ids | join(",")') == allowed ]]
# Recreate the Provider needed by the remaining Activity checks.
admin -f -X POST "$base/admin/providers" -H 'content-type: application/json' -d "{\"id\":\"multi\",\"name\":\"Multi endpoint\",\"endpoint\":{\"id\":\"one\",\"api_type\":\"openai_compatible\",\"base_url\":\"http://127.0.0.1:$upstream_port/v1\",\"socks5_proxy\":null,\"requires_credential\":true,\"credential_secret\":\"one\"}}" >/dev/null
# A completed batch is appended in groups of ten without depending on earlier Activity totals.
before_batch_count=$(activity_lines)
after_batch_count=$before_batch_count
for _ in $(seq 1 10); do
  curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"multi/model-a","messages":[]}' >/dev/null
  after_batch_count=$(activity_lines)
  [[ $after_batch_count -gt $before_batch_count ]] && break
done
[[ $((after_batch_count - before_batch_count)) -eq 10 ]]
stats=$(admin -f "$base/admin/activity/stats?since=0&buckets=24")
[[ $(printf '%s' "$stats" | jq -r .requests) -ge 10 ]]
[[ $(curl -fsS "$base/openapi.json" | jq -r '.components.schemas.Stats.required | index("provider_buckets") != null') == true ]]
[[ $(curl -fsS "$base/openapi.json" | jq -r '.components.schemas.Stats.required | index("filter_options") != null') == true ]]
[[ $(curl -fsS "$base/openapi.json" | jq -r '.components.schemas.Stats.required | index("reported_requests") != null and index("estimated_requests") != null') == true ]]
[[ $(curl -fsS "$base/openapi.json" | jq -r '.components.schemas.RequestLog.properties.cost_source.enum | join(",")') == reported,estimated ]]
[[ $(curl -fsS "$base/openapi.json" | jq -r '.components.schemas.RateLimitCooldown.properties.mode.enum | join(",")') == fixed,prefer_provider,provider_only ]]
[[ $(curl -fsS "$base/openapi.json" | jq -r '.components.schemas.EndpointView.properties | [has("rate_limit_cooldown"), has("rate_limit_cooldown_activity")] | join(",")') == true,true ]]
[[ $(curl -fsS "$base/openapi.json" | jq -r '.components.schemas.ProviderView.properties.pricing.allOf[0]."$ref"') == '#/components/schemas/PricingTable' ]]
[[ $(curl -fsS "$base/openapi.json" | jq -r '.paths["/admin/pricing"].get.responses["200"].content["application/json"].schema."$ref"') == '#/components/schemas/PricingTable' ]]
[[ $(curl -fsS "$base/openapi.json" | jq -r '.paths["/admin/activity/recalculate-costs"].post.requestBody.content["application/json"].schema.properties | has("source_instance_id")') == true ]]
[[ $(admin_status -X POST "$base/admin/activity/recalculate-costs" -H 'content-type: application/json' -d '{"source_instance_id":"remote-only"}') == 400 ]]
curl -fsS "$base/model-pricing" -o "$work/model-pricing.html"
grep -q 'id="pricing-view"' "$work/model-pricing.html"
[[ $(curl -fsS "$base/openapi.json" | jq -r '.components.schemas.Stats.properties.provider_buckets.items."$ref"') == '#/components/schemas/ActivityProviderBuckets' ]]
[[ $(curl -fsS "$base/openapi.json" | jq -r '.components.schemas.ActivityBucket.properties | has("input") and has("output")') == true ]]
[[ $(printf '%s' "$stats" | jq -r .input_tokens) -ge 4800 ]]
[[ $(printf '%s' "$stats" | jq -r '.buckets | length') == 24 ]]
[[ $(printf '%s' "$stats" | jq -r '[.buckets[] | select(.tokens != (.input + .output))] | length') == 0 ]]
[[ $(printf '%s' "$stats" | jq -r '[.buckets[] | select(.first_byte_samples > .samples or .generation_samples > .first_byte_samples or .generation_tokens > .output)] | length') == 0 ]]
[[ $(printf '%s' "$stats" | jq -r '[.buckets[] | select(.samples > 0 and .first_byte > .latency)] | length') == 0 ]]
[[ $(printf '%s' "$stats" | jq -r '(.buckets | map(.generation_tokens) | add) as $generated | (.buckets | map(.output) | add) as $output | $generated <= $output') == true ]]
[[ $(printf '%s' "$stats" | jq -r '.filter_options.providers | index("multi") != null') == true ]]
[[ $(printf '%s' "$stats" | jq -r --arg id "$unrestricted_id" --arg prefix "$unrestricted_prefix" '[.filter_options.api_keys[] | select(.id == $id and .prefix == $prefix)] | length') == 1 ]]
! printf '%s' "$stats" | grep -Fq "$unrestricted_secret"
[[ $(printf '%s' "$stats" | jq -r '[.buckets[].requests] | add') == $(printf '%s' "$stats" | jq -r .requests) ]]
[[ $(printf '%s' "$stats" | jq -r '.provider_buckets[] | select(.name == "multi") | .requests | length') == 24 ]]
[[ $(printf '%s' "$stats" | jq -r '.provider_buckets[] | select(.name == "multi") | [.requests[]] | add') == $(printf '%s' "$stats" | jq -r '.by_provider[] | select(.name == "multi") | .requests') ]]
[[ $(printf '%s' "$stats" | jq -r '.by_model | length > 0') == true ]]
[[ $(printf '%s' "$stats" | jq -r '.priced_requests > 0') == true ]]
[[ $(printf '%s' "$stats" | jq -r '.priced_requests == (.reported_requests + .estimated_requests)') == true ]]
[[ $(printf '%s' "$stats" | jq -r '.reported_requests > 0 and .estimated_requests > 0') == true ]]
[[ $(printf '%s' "$stats" | jq -r '[.buckets[] | select(.priced_requests != (.reported_requests + .estimated_requests))] | length') == 0 ]]
[[ $(printf '%s' "$stats" | jq -r '[.by_provider[], .by_model[], .by_api_key[] | select(.priced_requests != (.reported_requests + .estimated_requests))] | length') == 0 ]]
[[ $(printf '%s' "$stats" | jq -r '.priced_requests as $priced | ([.buckets[].priced_requests] | add) == $priced') == true ]]
[[ $(printf '%s' "$stats" | jq -r '.priced_requests as $priced | ([.by_model[].priced_requests] | add) == $priced') == true ]]
[[ $(printf '%s' "$stats" | jq -r --arg id "$unrestricted_id" '[.by_api_key[] | select(.id == $id and .name == "Multi endpoint")] | length > 0') == true ]]
[[ $(printf '%s' "$stats" | jq -r '.requests as $requests | ([.by_api_key[].requests] | add) == $requests') == true ]]
filtered_stats=$(admin -f "$base/admin/activity/stats?since=0&provider=multi&buckets=12")
[[ $(printf '%s' "$filtered_stats" | jq -r '.buckets | length') == 12 ]]
[[ $(printf '%s' "$filtered_stats" | jq '[.by_provider[] | select(.name != "multi")] | length') == 0 ]]
multi_filtered_stats=$(admin -f "$base/admin/activity/stats?since=0&providers=multi&models=multi/model-a&api_keys=$unrestricted_id&buckets=12")
[[ $(printf '%s' "$multi_filtered_stats" | jq -r '.requests > 0') == true ]]
[[ $(printf '%s' "$multi_filtered_stats" | jq '[.by_provider[] | select(.name != "multi")] + [.by_model[] | select(.name != "multi/model-a")] | length') == 0 ]]
[[ $(printf '%s' "$multi_filtered_stats" | jq -r '.filter_options.providers | length > 1') == true ]]
multi_filtered_logs=$(admin -f "$base/admin/activity/logs?since=0&providers=multi&models=multi/model-a&api_keys=$unrestricted_id&limit=1000")
[[ $(printf '%s' "$multi_filtered_logs" | jq --arg id "$unrestricted_id" '[.[] | select(.provider != "multi" or .model != "multi/model-a" or .gateway_api_key_id != $id)] | length') == 0 ]]
multi_filtered_page=$(admin -f "$base/admin/activity/logs/page?since=0&providers=multi&models=multi/model-a&api_keys=$unrestricted_id&limit=100")
[[ $(printf '%s' "$multi_filtered_page" | jq --arg id "$unrestricted_id" '[.data[] | select(.provider != "multi" or .model != "multi/model-a" or .gateway_api_key_id != $id)] | length') == 0 ]]
[[ $(printf '%s' "$multi_filtered_page" | jq -r '.total >= (.data | length) and (.data | length) > 0') == true ]]
logs=$(admin -f "$base/admin/activity/logs?since=0")
[[ $(printf '%s' "$logs" | jq 'length') -ge 4 ]]
filtered_logs=$(admin -f "$base/admin/activity/logs?since=0&provider=multi&limit=1000")
[[ $(printf '%s' "$filtered_logs" | jq '[.[] | select(.provider != "multi")] | length') == 0 ]]
log_page=$(admin -f "$base/admin/activity/logs/page?since=0&provider=multi&status=success&query=multi&offset=0&limit=2")
[[ $(printf '%s' "$log_page" | jq '.data | length') == 2 ]]
[[ $(printf '%s' "$log_page" | jq -r '.limit') == 2 ]]
[[ $(printf '%s' "$log_page" | jq -r '.total') -ge 2 ]]
[[ $(printf '%s' "$log_page" | jq '[.data[] | select(.provider != "multi" or .status >= 400)] | length') == 0 ]]
[[ $(admin -f "$base/admin/activity/logs/page?since=0&limit=0" | jq -r '.limit') == 1 ]]
stats=$(admin -f "$base/admin/activity/stats?since=0")
[[ $(printf '%s' "$stats" | jq -r '.cost > 0') == true ]]
logs=$(admin -f "$base/admin/activity/logs?since=0")
[[ $(printf '%s' "$logs" | jq '[.[] | select(.cost == 0.0042)] | length') -ge 4 ]]
[[ $(printf '%s' "$logs" | jq -r --arg id "$unrestricted_id" --arg prefix "$unrestricted_prefix" '[.[] | select(.gateway_api_key_id == $id and .gateway_api_key_note == "Multi endpoint" and .gateway_api_key_prefix == $prefix)] | length > 0') == true ]]
! printf '%s' "$logs" | grep -Fq "$unrestricted_secret"
# Activity data can be previewed, range-filtered, and retention is persisted through the control API.
summary=$(admin -f "$base/admin/activity/export/preview?since=0")
[[ $(printf '%s' "$summary" | jq -r .records) -gt 0 ]]
[[ $(printf '%s' "$summary" | jq -r .estimated_bytes) -gt 0 ]]
[[ $(admin -f "$base/admin/activity/settings" | jq -r .retention_days) == 30 ]]
[[ $(admin_status -X PATCH "$base/admin/activity/settings" -H 'content-type: application/json' -d '{"retention_days":0}') == 400 ]]
[[ $(admin -f -X PATCH "$base/admin/activity/settings" -H 'content-type: application/json' -d '{"retention_days":45}' | jq -r .retention_days) == 45 ]]
[[ $(jq -r .retention_days "$work/data/activity-settings.json") == 45 ]]
old_retained_at=$(( $(date +%s) - 2 * 86400 ))
old_retained_day=$(python3 -c "import datetime; print(datetime.datetime.fromtimestamp($old_retained_at, datetime.timezone.utc).strftime('%Y-%m-%d'))")
# Legacy records without upstream_model remain importable for backward compatibility.
old_retained_payload="{\"format\":\"yabane-activity\",\"version\":1,\"instance_id\":\"retention-test\",\"records\":[{\"timestamp\":$old_retained_at,\"request_id\":\"req-retention-old\",\"path\":\"/v1/responses\",\"model\":\"old/model\",\"provider\":\"old\",\"endpoint\":\"old\",\"status\":200,\"latency_ms\":1,\"input_tokens\":0,\"output_tokens\":0,\"cached_tokens\":0,\"cost\":null,\"streaming\":false}]}"
[[ $(admin -f -X POST "$base/admin/activity/import" -H 'content-type: application/json' -d "$old_retained_payload" | jq -r .imported) == 1 ]]
# Imported records join the day file they belong to.
[[ -s "data/activity/$old_retained_day.jsonl" ]]
admin -f -X PATCH "$base/admin/activity/settings" -H 'content-type: application/json' -d '{"retention_days":1}' >/dev/null
[[ $(admin -f "$base/admin/activity/logs?since=0&limit=1000" | jq '[.[] | select(.request_id == "req-retention-old")] | length') == 0 ]]
# A day that left the window is removed as a whole file instead of being rewritten.
[[ ! -e "data/activity/$old_retained_day.jsonl" ]]
! grep -rq 'req-retention-old' data/activity/
admin -f -X PATCH "$base/admin/activity/settings" -H 'content-type: application/json' -d '{"retention_days":45}' >/dev/null
# Activity exports are portable metadata snapshots. Imports preview and deduplicate by source instance and request ID.
admin -f -D activity-export.headers "$base/admin/activity/export?since=0" > activity-export.json
grep -Eq 'content-disposition: attachment; filename="yabane-activity-[0-9]+.json"' <(tr -d '\r' < activity-export.headers)
[[ $(jq -r .format activity-export.json) == yabane-activity ]]
[[ $(jq -r .version activity-export.json) == 1 ]]
[[ $(jq -r '.instance_id | length' activity-export.json) == 32 ]]
export_count=$(jq '.records | length' activity-export.json)
import_preview=$(admin -f -X POST "$base/admin/activity/import/preview" -H 'content-type: application/json' --data-binary @activity-export.json)
[[ $(printf '%s' "$import_preview" | jq -r .imported) == 0 ]]
[[ $(printf '%s' "$import_preview" | jq -r .duplicates) == "$export_count" ]]
import_result=$(admin -f -X POST "$base/admin/activity/import" -H 'content-type: application/json' --data-binary @activity-export.json)
[[ $(printf '%s' "$import_result" | jq -r .imported) == 0 ]]
[[ $(printf '%s' "$import_result" | jq -r .duplicates) == "$export_count" ]]
imported_at=$(date +%s)
import_payload="{\"format\":\"yabane-activity\",\"version\":1,\"instance_id\":\"remote-instance\",\"exported_at\":$imported_at,\"records\":[{\"timestamp\":$imported_at,\"request_id\":\"req-imported-remote\",\"path\":\"/v1/responses\",\"model\":\"remote/model\",\"provider\":\"remote-only\",\"endpoint\":\"remote-endpoint\",\"status\":200,\"latency_ms\":42,\"input_tokens\":10,\"output_tokens\":5,\"cached_tokens\":0,\"cost\":null,\"streaming\":false}]}"
import_result=$(admin -f -X POST "$base/admin/activity/import" -H 'content-type: application/json' -d "$import_payload")
[[ $(printf '%s' "$import_result" | jq -r .imported) == 1 ]]
[[ $(admin -f "$base/admin/activity/logs?since=0&limit=1000" | jq '[.[] | select(.request_id == "req-imported-remote" and .source_instance_id == "remote-instance" and .provider == "remote-only")] | length') == 1 ]]
import_result=$(admin -f -X POST "$base/admin/activity/import" -H 'content-type: application/json' -d "$import_payload")
[[ $(printf '%s' "$import_result" | jq -r .duplicates) == 1 ]]
# Records without a per-record origin belong to the export-level instance. This avoids
# collapsing coincident request IDs from distinct direct-export sources.
local_request=$(jq -r '.records[] | select(.source_instance_id == null) | .request_id' activity-export.json | head -1)
local_record=$(jq -c --arg id "$local_request" '.records[] | select(.request_id == $id)' activity-export.json)
relay_payload=$(jq -cn --argjson record "$local_record" '{format:"yabane-activity",version:1,instance_id:"relay-instance",records:[$record]}')
import_result=$(admin -f -X POST "$base/admin/activity/import" -H 'content-type: application/json' -d "$relay_payload")
[[ $(printf '%s' "$import_result" | jq -r .imported) == 1 ]]
import_result=$(admin -f -X POST "$base/admin/activity/import" -H 'content-type: application/json' -d "$relay_payload")
[[ $(printf '%s' "$import_result" | jq -r .duplicates) == 1 ]]
[[ $(admin_status -X POST "$base/admin/activity/import/preview" -H 'content-type: application/json' -d '{"format":"unknown","version":1,"records":[]}') == 400 ]]
[[ $(admin_status -X POST "$base/admin/activity/import" -H 'content-type: application/json' -d '{"format":"unknown","version":1,"records":[]}') == 400 ]]
[[ $(curl -fsS "$base/openapi.json" | jq -r '.paths["/admin/activity/import"].post.responses | has("500")') == true ]]
# Management API keys call control endpoints without a browser session.
management=$(admin -f -X POST "$base/admin/management-keys" -H 'content-type: application/json' -d '{"name":"E2E","expires_at":null}')
management_secret=$(printf '%s' "$management" | jq -r .secret)
management_id=$(printf '%s' "$management" | jq -r .api_key.id)
[[ $management_secret == yab_mgmt_* ]]
[[ $(status "$base/admin/activity/stats?since=0" -H "Authorization: Bearer $management_secret") == 200 ]]
[[ $(status "$base/admin/providers" -H "Authorization: Bearer $management_secret") == 200 ]]
[[ $(admin -f "$base/admin/management-keys" | jq -r --arg id "$management_id" '.[] | select(.id == $id) | .last_used_at != null') == true ]]
[[ $(jq -r --arg id "$management_id" '.management_api_keys[] | select(.id == $id) | .last_used_at != null' data/admin.json) == true ]]
# Management keys cannot touch the profile or management-key endpoints.
[[ $(status -X PATCH "$base/admin/profile" -H "Authorization: Bearer $management_secret" -H 'content-type: application/json' -d '{"username":"x","email":"x@example.com"}') == 401 ]]
admin -f -X DELETE "$base/admin/management-keys/$management_id" >/dev/null
[[ $(status "$base/admin/providers" -H "Authorization: Bearer $management_secret") == 401 ]]
# Live API docs and the embedded OpenAPI spec are public.
[[ $(curl -sS -o /dev/null -w '%{http_code}' "$base/docs") == 200 ]]
[[ $(curl -sS "$base/openapi.json" | jq -r .openapi) == 3.0.3 ]]
# Verify browser readiness waiting against a held HTTP response body before UI scans.
node "$repo/tests/console-view-readiness.mjs"
session_cookie=$(awk '$6 == "yabane_session" { print $7 }' "$cookie" | tail -1)
YABANE_UI_BASE="$base" YABANE_SESSION_COOKIE="$session_cookie" node "$repo/tests/responsive-ui.mjs"
# A stale session must fail authenticated verification, not silently pass a login-only run.
if YABANE_UI_BASE="$base" YABANE_SESSION_COOKIE=invalid-fixture-session node "$repo/tests/responsive-ui.mjs" >invalid-ui-session.log 2>&1; then
  echo 'Browser verification silently accepted an invalid administrator session' >&2; exit 1
fi
grep -q 'refusing to skip authenticated coverage' invalid-ui-session.log
admin -f -X PATCH "$base/admin/auth" -H 'content-type: application/json' -d '{"enabled":false}' >/dev/null
[[ $(status "$base/v1/models") == 200 ]]
admin -f -X PATCH "$base/admin/auth" -H 'content-type: application/json' -d '{"enabled":true}' >/dev/null
[[ $(status "$base/v1/models") == 401 ]]
admin -f -X POST "$base/admin/logout" >/dev/null
[[ $(admin_status "$base/admin/providers") == 401 ]]
# Exercise the real logged-out console separately: authenticated responsive coverage cannot verify login focus.
YABANE_UI_BASE="$base" node "$repo/tests/responsive-ui.mjs"
login_status=$(curl -sS -c "$cookie" -o response.json -w '%{http_code}' -X POST "$base/admin/login" -H 'content-type: application/json' -d '{"username":"admin","email":null,"password":"password123","turnstile_token":"XXXX.DUMMY.TOKEN.XXXX"}')
[[ $login_status == 204 ]]
[[ $(admin_status "$base/admin/providers") == 200 ]]
[[ $(status -X PATCH "$base/admin/profile" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"username":"intruder","email":"intruder@example.com","current_password":"","new_password":""}') == 401 ]]
admin -f -X PATCH "$base/admin/profile" -H 'content-type: application/json' -d '{"username":"owner","email":"owner@example.com","current_password":"","new_password":""}' >/dev/null
session=$(admin -f "$base/admin/session")
[[ $(printf '%s' "$session" | jq -r .username) == owner ]]
[[ $(printf '%s' "$session" | jq -r .email) == owner@example.com ]]
[[ $(admin_status -X PATCH "$base/admin/profile" -H 'content-type: application/json' -d '{"username":"owner","email":"owner@example.com","current_password":"wrong","new_password":"newpassword123"}') == 403 ]]
# Graceful shutdown flushes a final batch smaller than ten records.
before_shutdown_count=$(activity_lines)
curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"multi/model-a","messages":[]}' >/dev/null
kill -TERM "$pid"
wait "$pid"
pid=
[[ $(activity_lines) -eq $((before_shutdown_count + 1)) ]]
# The process-wide CLI override leaves compiled Extensions visible but prevents every Hook and runtime enablement.
"$binary" --no-extensions --addr "127.0.0.1:$port" >no-extensions.log 2>&1 & pid=$!
for _ in $(seq 1 50); do curl -sf "$base/healthz" >/dev/null && break; sleep .1; done
[[ $(curl -sS -c "$cookie" -o /dev/null -w '%{http_code}' -X POST "$base/admin/login" -H 'content-type: application/json' -d '{"username":"owner","email":null,"password":"password123","turnstile_token":""}') == 204 ]]
# Credential health is runtime state only: a restart starts with every identity
# eligible instead of resurrecting a cooldown that may no longer apply.
[[ $(restart_cooling) == false ]]
cli_extension=$(admin -f "$base/admin/extensions" | jq -c '.[] | select(.id == "request-defaults")')
[[ $(printf '%s' "$cli_extension" | jq -r '.enabled') == false ]]
[[ $(printf '%s' "$cli_extension" | jq -r '.runtime_configurable') == false ]]
[[ $(admin_status -X PATCH "$base/admin/extensions/request-defaults" -H 'content-type: application/json' -d '{"enabled":true}') == 409 ]]
cli_without_defaults=$(curl -sf -X POST "$base/v1/chat/completions" -H "Authorization: Bearer $unrestricted_secret" -H 'content-type: application/json' -d '{"model":"multi/model-a","messages":[]}')
[[ $(printf '%s' "$cli_without_defaults" | jq -r .extra) == null ]]
[[ $(jq -r '.enabled["request-defaults"]' data/extensions.json) == true ]]
# Model listing serves the last successful discovery cache even when every live
# upstream is unavailable; refreshing models remains an explicit admin action.
kill "$upstream_pid"
wait "$upstream_pid" || true
upstream_pid=
cached_status=$(status "$base/v1/models" -H "Authorization: Bearer $unrestricted_secret")
if [[ $cached_status != 200 ]]; then
  echo "cached model listing returned HTTP $cached_status after upstream shutdown" >&2
  cat response.json >&2
  exit 1
fi
cached_models=$(<response.json)
[[ $(printf '%s' "$cached_models" | jq '[.data[] | select(.id == "multi/model-a")] | length') == 1 ]]
kill -TERM "$pid"
wait "$pid"
pid=
# Cross-file reference validation runs on the real startup path instead of allowing
# a manually corrupted route file to survive until an inference request fails.
cp data/routes.json data/routes.valid.json
cat >data/routes.json <<'JSON'
[{"pattern":"dangling-startup","targets":[{"provider_id":"missing-provider","endpoint_id":"missing-endpoint","credential_id":"missing-key","upstream_model":"model","weight":100,"enabled":true}]}]
JSON
"$binary" --addr "127.0.0.1:$port" >dangling-configuration.log 2>&1 & pid=$!
for _ in $(seq 1 50); do
  if ! kill -0 "$pid" 2>/dev/null; then break; fi
  sleep .02
done
if kill -0 "$pid" 2>/dev/null; then
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pid=
  echo "dangling configuration unexpectedly started" >&2
  exit 1
fi
if wait "$pid"; then
  pid=
  echo "dangling configuration unexpectedly exited successfully" >&2
  exit 1
fi
pid=
grep -q "model route 'dangling-startup' refers to unknown Provider 'missing-provider'" dangling-configuration.log
mv data/routes.valid.json data/routes.json
echo 'Authentication and routing E2E passed'
