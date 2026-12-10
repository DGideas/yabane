// GEMINI-01..10: native content, routing, credentials, discovery, SSE, accounting
// and conversion from the OpenAI/Anthropic surfaces.
// Loopback only, fake keys, private data directory; no production configuration.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdir, mkdtemp, rm } from 'node:fs/promises';
import http from 'node:http';
import { tmpdir } from 'node:os';
import path from 'node:path';

const binary = path.resolve(process.argv[2] || 'target/debug/yabane');
const work = await mkdtemp(path.join(tmpdir(), 'yabane-gemini-'));
const servers = [];
let child;
let importChild;
let serverLog = '';
const listen = async handler => {
  const server = http.createServer(handler); servers.push(server);
  server.listen(0, '127.0.0.1'); await once(server, 'listening'); return server;
};
const origin = server => `http://127.0.0.1:${server.address().port}`;
const request = (url, options = {}) => fetch(url, { ...options, redirect: 'manual', signal: AbortSignal.timeout(8000) });
const json = body => ({ headers: { 'content-type': 'application/json' }, body: JSON.stringify(body) });
const pause = ms => new Promise(resolve => setTimeout(resolve, ms));
try {
  const exchanges = [];
  const pages = [];
  let catalogMode = 'normal';
  let streamError = false;
  let providerStatus = 200;
  const reply = { candidates: [{ index: 0, content: { role: 'model', parts: [{ functionCall: { name: 'lookup', args: { n: 7 } }, thoughtSignature: 'opaque-signature' }] }, finishReason: 'STOP' }], usageMetadata: { promptTokenCount: 20, candidatesTokenCount: 3, thoughtsTokenCount: 5, cachedContentTokenCount: 4 } };
  const sse = `data: ${JSON.stringify({ candidates: [{ index: 0, content: reply.candidates[0].content }] })}\r\n\r\ndata: ${JSON.stringify({ candidates: [{ index: 0, finishReason: 'STOP' }] })}\n\ndata: ${JSON.stringify({ usageMetadata: reply.usageMetadata })}\n\n`;
  const provider = await listen(async (req, res) => {
    const chunks = []; for await (const chunk of req) chunks.push(chunk);
    const body = Buffer.concat(chunks).toString();
    const url = new URL(req.url, 'http://fixture');
    assert.equal(req.headers.authorization, undefined);
    assert.equal(req.headers['x-goog-api-key'], 'provider-secret');
    if (req.method === 'GET') {
      pages.push(url.searchParams.get('pageToken'));
      res.setHeader('content-type', 'application/json');
      if (catalogMode === 'empty') { res.end('{}'); return; }
      if (catalogMode === 'repeat') { res.end('{"models":[],"nextPageToken":"repeat"}'); return; }
      res.end(JSON.stringify(url.searchParams.has('pageToken')
        ? { models: [{ name: 'models/google/namespaced', supportedGenerationMethods: ['generateContent'] }] }
        : { models: [{ name: 'models/gemini-4-hydrogen', supportedGenerationMethods: ['generateContent'], inputTokenLimit: 1048576 }, { name: 'models/embedding', supportedGenerationMethods: ['embedContent'] }], nextPageToken: 'page+2/&' }));
      return;
    }
    exchanges.push({ url: req.url, body, headers: req.headers });
    if (providerStatus !== 200) { res.writeHead(providerStatus, { 'content-type': 'application/json', 'retry-after': '1', location: 'http://127.0.0.1:1/must-not-follow' }); res.end('{"error":{"code":429,"message":"provider failure unchanged"}}'); return; }
    res.writeHead(200, { 'content-type': url.pathname.endsWith(':streamGenerateContent') ? 'text/event-stream' : 'application/json' });
    if (url.pathname.endsWith(':streamGenerateContent')) {
      // Split inside UTF-8/SSE boundaries, but preserve the Provider's bytes.
      const bytes = Buffer.from(streamError ? 'data: {"error":{"code":500,"message":"native stream failure"}}\n\n' : sse); res.write(bytes.subarray(0, 13)); res.write(bytes.subarray(13, 53)); res.end(bytes.subarray(53));
    } else res.end(JSON.stringify(reply));
  });
  const reservation = await listen((req, res) => res.end());
  const base = origin(reservation); const port = reservation.address().port;
  await new Promise(resolve => reservation.close(resolve));
  child = spawn(binary, ['--addr', `127.0.0.1:${port}`], { cwd: work, env: { PATH: process.env.PATH }, stdio: ['ignore', 'pipe', 'pipe'] });
  let spawnError; child.on('error', error => { spawnError = error; });
  for (const stream of [child.stdout, child.stderr]) stream.on('data', chunk => { serverLog = (serverLog + chunk).slice(-32000); });
  let ready = false;
  for (let i = 0; i < 100; i++) {
    if (spawnError) throw spawnError;
    if (child.exitCode !== null) throw new Error(`Yabane exited: ${serverLog}`);
    try { ready = (await request(`${base}/healthz`)).ok; } catch { /* readiness polling */ }
    if (ready) break; await pause(50);
  }
  assert.ok(ready, serverLog);
  const setup = await request(`${base}/admin/setup`, { method: 'POST', ...json({ username: 'fixture', email: 'fixture@example.test', password: 'fixture-password' }) });
  assert.equal(setup.status, 204);
  const cookie = setup.headers.get('set-cookie').split(';')[0];
  const admin = async (route, method = 'GET', body) => {
    const options = body === undefined ? {} : json(body);
    const response = await request(`${base}${route}`, { ...options, method, headers: { ...options.headers, cookie } });
    assert.ok(response.ok, `${route}: ${response.status} ${response.ok ? '' : await response.text()}`);
    return response.status === 204 ? null : response.json();
  };
  const types = await admin('/admin/endpoint-types');
  assert.ok(JSON.stringify(types).includes('Google Gemini'));
  await admin('/admin/providers', 'POST', { id: 'google', name: 'Google fixture', endpoint: { id: 'native', api_type: 'gemini', base_url: `${origin(provider)}/v1beta`, requires_credential: true, credential_secret: 'provider-secret' } });
  await admin('/admin/providers/google/models/refresh', 'POST');
  const providers = await admin('/admin/providers');
  const google = providers.find(provider => provider.id === 'google');
  assert.deepEqual(google.discovered_models, ['gemini-4-hydrogen', 'google/namespaced']);
  assert.ok(pages.includes('page+2/&'), 'opaque pagination token is URL-encoded');
  const reserved = await request(`${base}/admin/providers/google`, { method: 'PATCH', ...json({ extra_headers: { 'x-goog-api-key': 'must-not-override' } }), headers: { 'content-type': 'application/json', cookie } });
  assert.equal(reserved.status, 400);
  const created = await admin('/admin/auth/keys', 'POST', { note: 'fixture', provider_ids: ['google'] });
  const key = created.secret || created.api_key?.secret || created.key?.secret;
  assert.ok(key, `missing created key: ${Object.keys(created)}`);
  const endpoint = `${base}/v1/models/google/gemini-4-hydrogen:generateContent`;
  const payload = ' { "contents": [{"role":"model","parts":[{"functionCall":{"name":"lookup","args":{"n":7}},"thoughtSignature":"opaque-signature"}]},{"role":"user","parts":[{"functionResponse":{"name":"lookup","response":{"ok":true}}},{"inlineData":{"mimeType":"image/png","data":"fixture"}}]}], "generationConfig":{"thinkingConfig":{"thinkingLevel":"MEDIUM"}}, "tools": [{"functionDeclarations":[{"name":"lookup","parameters":{"type":"OBJECT","properties":{}}}]}] } ';
  const call = (url = endpoint, headers = { 'x-goog-api-key': key }, body = payload) => request(url, { method: 'POST', headers: { 'content-type': 'application/json', ...headers }, body });
  assert.equal((await call(endpoint, {})).status, 401);
  assert.equal((await call(endpoint, { 'x-goog-api-key': 'wrong' })).status, 401);
  await admin('/admin/providers', 'POST', { id: 'other', name: 'Other', endpoint: { api_type: 'gemini', base_url: `${origin(provider)}/v1`, requires_credential: true, credential_secret: 'provider-secret' } });
  assert.equal((await call(endpoint.replace('/google/', '/other/'))).status, 403, 'Provider scopes apply to native keys');
  assert.equal((await call(endpoint.replace('/v1/models/', '/v1beta/models/'))).status, 404, 'client-facing APIs use only /v1');
  const otherKey = (await admin('/admin/auth/keys', 'POST', { note: 'v1 Provider fixture', provider_ids: ['other'] })).secret;
  const otherEndpoint = endpoint.replace('/google/', '/other/');
  for (const [action, expected, expectedPath] of [
    [':generateContent', JSON.stringify(reply), '/v1/models/gemini-4-hydrogen:generateContent'],
    [':streamGenerateContent?alt=sse', sse, '/v1/models/gemini-4-hydrogen:streamGenerateContent?alt=sse'],
  ]) {
    const result = await call(otherEndpoint.replace(':generateContent', action), { 'x-goog-api-key': otherKey });
    assert.equal(result.status, 200); assert.equal(await result.text(), expected);
    assert.equal(exchanges.at(-1).url, expectedPath, '/v1 Provider root is retained independently of caller route');
  }
  await admin('/admin/providers/other/models/refresh', 'POST');
  assert.deepEqual((await admin('/admin/providers')).find(provider => provider.id === 'other').discovered_models, ['gemini-4-hydrogen', 'google/namespaced']);
  assert.equal((await call(endpoint, { authorization: 'Bearer wrong', 'x-goog-api-key': key })).status, 401);
  for (const headers of [{ 'x-goog-api-key': key }, { authorization: `Bearer ${key}`, 'x-goog-api-key': 'must-not-forward' }]) {
    const result = await call(endpoint, headers);
    assert.equal(result.status, 200); assert.deepEqual(await result.json(), reply);
    assert.equal(result.headers.get('x-yabane-protocol-conversion'), null);
    assert.ok(result.headers.get('x-yabane-request-id'));
    assert.equal(exchanges.at(-1).body, payload, 'native request bytes and signatures survive exactly');
    assert.equal(exchanges.at(-1).url, '/v1beta/models/gemini-4-hydrogen:generateContent');
  }
  await admin('/admin/extensions/traffic-capture/status', 'PATCH', { active: true, remaining: 1, expires_at: Math.floor(Date.now() / 1000) + 60, provider_id: 'google', endpoint_id: 'native', model: '', body_limit: 8192, retention_days: 1, redacted_headers: [] });
  const stream = await call(endpoint.replace(':generateContent', ':streamGenerateContent?alt=sse'));
  assert.equal(await stream.text(), sse);
  assert.equal(exchanges.at(-1).url, '/v1beta/models/gemini-4-hydrogen:streamGenerateContent?alt=sse');
  let captures = [];
  for (let i = 0; i < 100; i++) {
    captures = await admin('/admin/extensions/traffic-capture/captures');
    if (captures.length) break;
    await pause(20);
  }
  assert.ok(captures.length, 'native exchange capture persisted');
  const capture = await admin(`/admin/extensions/traffic-capture/captures/${captures[0].request_id}`);
  assert.equal(capture.upstream_protocol, 'gemini');
  assert.equal(capture.request_headers.find(header => header.name === 'x-goog-api-key').value, '[REDACTED]');
  assert.ok(!JSON.stringify(capture).includes('provider-secret'), 'Provider key cannot reach observers');
  const before = exchanges.length;
  for (const suffix of [':countTokens', ':generateContent?key=secret', ':streamGenerateContent?alt=json']) {
    assert.equal((await call(endpoint.replace(':generateContent', suffix))).status, 400);
  }
  assert.equal((await call(endpoint, undefined, '[]')).status, 400);
  assert.equal(exchanges.length, before, 'invalid requests never reach Provider');
  // GEMINI-07..10: OpenAI/Anthropic callers reach the Gemini Endpoint through
  // conversion, and Gemini signatures round-trip through the caller's opaque fields.
  const bearer = { 'content-type': 'application/json', authorization: `Bearer ${key}` };
  const post = (route, body) => request(`${base}${route}`, { method: 'POST', headers: bearer, body: JSON.stringify(body) });
  const sent = () => JSON.parse(exchanges.at(-1).body);
  const tools = [{ type: 'function', name: 'lookup', parameters: { type: 'object', properties: { n: { type: 'integer' } } } }];
  const converted = await post('/v1/responses', { model: 'google/gemini-4-hydrogen', input: 'Hi', instructions: 'Be brief', reasoning: { effort: 'medium' }, tools, store: false });
  assert.equal(converted.status, 200);
  assert.equal(converted.headers.get('x-yabane-protocol-conversion'), 'gemini->openai_responses');
  assert.equal(exchanges.at(-1).url, '/v1beta/models/gemini-4-hydrogen:generateContent');
  assert.equal(exchanges.at(-1).headers['x-goog-api-key'], 'provider-secret');
  assert.deepEqual(sent(), {
    contents: [{ role: 'user', parts: [{ text: 'Hi' }] }],
    systemInstruction: { parts: [{ text: 'Be brief' }] },
    tools: [{ functionDeclarations: [{ name: 'lookup', parametersJsonSchema: tools[0].parameters }] }],
    generationConfig: { thinkingConfig: { thinkingLevel: 'medium' } },
  }, 'fresh Gemini body: no model, store or other caller-only fields');
  const answer = await converted.json();
  assert.deepEqual(answer.output.map(item => item.type), ['reasoning', 'function_call']);
  const [reasoning, functionCall] = answer.output;
  assert.match(reasoning.encrypted_content, /^yabane-gemini-v1:[A-Za-z0-9_-]+:opaque-signature$/);
  assert.equal(functionCall.arguments, '{"n":7}');
  assert.deepEqual([answer.usage.input_tokens, answer.usage.output_tokens, answer.usage.input_tokens_details.cached_tokens], [20, 8, 4]);
  const replay = await post('/v1/responses', { model: 'google/gemini-4-hydrogen', stream: true, tools, input: [
    { role: 'user', content: 'Hi' }, reasoning, functionCall, { type: 'function_call_output', call_id: functionCall.call_id, output: '42' },
  ] });
  assert.equal(replay.status, 200);
  const replayEvents = await replay.text();
  assert.equal(exchanges.at(-1).url, '/v1beta/models/gemini-4-hydrogen:streamGenerateContent?alt=sse');
  assert.deepEqual(sent().contents.slice(1), [
    { role: 'model', parts: [{ functionCall: { name: 'lookup', args: { n: 7 }, id: functionCall.call_id }, thoughtSignature: 'opaque-signature' }] },
    { role: 'user', parts: [{ functionResponse: { id: functionCall.call_id, name: 'lookup', response: { output: '42' } } }] },
  ], 'the tagged signature returns to its function call');
  assert.match(replayEvents, /event: response\.completed/);
  assert.match(replayEvents, /"input_tokens":20/, 'trailing usage-only frame is included');
  const anthropic = await post('/v1/messages', { model: 'google/gemini-4-hydrogen', max_tokens: 64, stream: true, messages: [{ role: 'user', content: 'Hi' }] });
  assert.equal(anthropic.status, 200);
  assert.equal(anthropic.headers.get('x-yabane-protocol-conversion'), 'gemini->anthropic_messages');
  const anthropicEvents = await anthropic.text();
  assert.match(anthropicEvents, /"type":"redacted_thinking","data":"yabane-gemini-v1:[A-Za-z0-9_-]+:opaque-signature"/);
  assert.match(anthropicEvents, /"stop_reason":"tool_use"/);
  assert.match(anthropicEvents, /event: message_stop/);
  assert.deepEqual(sent().generationConfig, { maxOutputTokens: 64 });
  const anthropicXApiKey = await request(`${base}/v1/messages`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', 'x-api-key': key },
    body: JSON.stringify({ model: 'google/gemini-4-hydrogen', max_tokens: 64, messages: [{ role: 'user', content: 'Hi' }] }),
  });
  assert.equal(anthropicXApiKey.status, 200, 'Anthropic surface accepts Gateway key in x-api-key');
  assert.equal(exchanges.at(-1).headers['x-api-key'], undefined, 'caller x-api-key is stripped before forwarding');
  assert.equal(exchanges.at(-1).headers['x-goog-api-key'], 'provider-secret');
  assert.equal((await request(`${base}/v1/messages`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', authorization: 'Bearer wrong', 'x-api-key': key },
    body: JSON.stringify({ model: 'google/gemini-4-hydrogen', max_tokens: 64, messages: [{ role: 'user', content: 'Hi' }] }),
  })).status, 401, 'explicit Authorization does not fall back to x-api-key');
  assert.equal((await request(`${base}/v1/chat/completions`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', 'x-api-key': key },
    body: JSON.stringify({ model: 'google/gemini-4-hydrogen', messages: [{ role: 'user', content: 'Hi' }] }),
  })).status, 401, 'x-api-key is accepted only on /v1/messages');
  const chat = await post('/v1/chat/completions', { model: 'google/gemini-4-hydrogen', messages: [
    { role: 'user', content: 'Hi' },
    { role: 'assistant', content: null, tool_calls: [{ id: 'c1', type: 'function', function: { name: 'lookup', arguments: '{}' } }] },
    { role: 'tool', tool_call_id: 'c1', content: 'ok' },
  ] });
  assert.equal(chat.status, 200);
  assert.equal((await chat.json()).choices[0].finish_reason, 'tool_calls');
  assert.equal(sent().contents[1].parts[0].thoughtSignature, 'skip_thought_signature_validator', 'Chat has no signature field');
  const beforeInvalid = exchanges.length;
  const unsupported = await post('/v1/chat/completions', { model: 'google/gemini-4-hydrogen', messages: [{ role: 'user', content: 'Hi' }], reasoning_effort: 'xhigh' });
  assert.equal(unsupported.status, 400);
  assert.equal(exchanges.length, beforeInvalid, 'unrepresentable controls fail before the Provider');
  assert.equal((await request(`${base}/v1/models`, { headers: { 'x-goog-api-key': key } })).status, 401, 'Google header is accepted only on native Gemini');
  const models = await request(`${base}/v1/models`, { headers: { authorization: `Bearer ${key}` } });
  assert.ok((await models.json()).data.some(model => model.id === 'google/gemini-4-hydrogen'));
  // Explicit alias rewriting and native namespaces are path routing, not JSON rewriting.
  await admin('/admin/routes', 'POST', { pattern: 'hydrogen', targets: [{ provider_id: 'google', endpoint_id: 'native', upstream_model: 'google/namespaced', credential_id: '', weight: 100 }] });
  const alias = await call(`${base}/v1/models/hydrogen:generateContent`); assert.equal(alias.status, 200); await alias.text();
  assert.equal(exchanges.at(-1).url, '/v1beta/models/google/namespaced:generateContent');
  // User's Model Router shape: public gemini4-xxx -> Provider model
  // models/gemini4-xxx. Both Google resource names and bare IDs are valid targets.
  const routerChecks = [];
  for (const [pattern, target] of [['gemini4-xxx', 'models/gemini4-xxx'], ['gemini4-bare', 'gemini4-xxx'], ['google-ai-studio/models/gemini4-xxx', 'models/gemini4-xxx']]) {
    await admin('/admin/routes', 'POST', { pattern, targets: [{ provider_id: 'google', endpoint_id: 'native', upstream_model: target, credential_id: '', weight: 100 }] });
    for (const action of ['generateContent', 'streamGenerateContent']) {
      const result = await call(`${base}/v1/models/${pattern}:${action}`);
      assert.equal(result.status, 200); assert.equal(await result.text(), action === 'generateContent' ? JSON.stringify(reply) : sse);
      assert.equal(exchanges.at(-1).url, `/v1beta/models/gemini4-xxx:${action}${action === 'streamGenerateContent' ? '?alt=sse' : ''}`, 'router alias and Google resource prefix are resolved independently');
      assert.equal(exchanges.at(-1).body, payload);
      routerChecks.push({ requestId: result.headers.get('x-yabane-request-id'), pattern, target });
    }
  }
  const convertedAlias = await request(`${base}/v1/responses`, { method: 'POST', ...json({ model: 'hydrogen', input: 'fixture' }), headers: { 'content-type': 'application/json', authorization: `Bearer ${key}` } });
  assert.equal(convertedAlias.status, 200, 'an explicit route to a Gemini Endpoint serves converted callers'); await convertedAlias.text();
  assert.equal(exchanges.at(-1).url, '/v1beta/models/google/namespaced:generateContent');
  for (const status of [400, 429, 307]) {
    providerStatus = status;
    const error = await call(); assert.equal(error.status, status);
    assert.equal(await error.text(), '{"error":{"code":429,"message":"provider failure unchanged"}}');
    if (status !== 307) assert.equal(error.headers.get('x-yabane-error-origin'), 'upstream');
  }
  providerStatus = 200;
  streamError = true;
  const failedStream = await call(endpoint.replace(':generateContent', ':streamGenerateContent'));
  const failedStreamId = failedStream.headers.get('x-yabane-request-id');
  assert.equal(await failedStream.text(), 'data: {"error":{"code":500,"message":"native stream failure"}}\n\n');
  const activity = await admin('/admin/activity/logs');
  const logs = Array.isArray(activity) ? activity : activity.requests || activity.records;
  assert.ok(logs, `activity shape ${Object.keys(activity)}`);
  const log = logs.find(log => log.model === 'google/gemini-4-hydrogen' && log.status === 200 && log.streaming && log.caller_protocol === 'gemini');
  assert.ok(log, 'streaming native Activity recorded');
  const convertedLog = logs.find(log => log.caller_protocol === 'openai_responses' && log.upstream_protocol === 'gemini' && log.streaming);
  assert.ok(convertedLog, 'converted Gemini Activity recorded');
  assert.equal(convertedLog.status, 200); assert.equal(convertedLog.upstream_model, 'gemini-4-hydrogen');
  assert.equal(convertedLog.input_tokens, 20); assert.equal(convertedLog.output_tokens, 8); assert.equal(convertedLog.finish_reason, 'STOP');
  for (const check of routerChecks) {
    const record = logs.find(record => record.request_id === check.requestId);
    assert.equal(record.model, check.pattern, 'Activity retains the public router alias');
    assert.equal(record.upstream_model, check.target, 'Activity retains the exact configured Provider model name');
    assert.equal(record.caller_protocol, 'gemini');
    assert.equal(record.route_mode, 'weighted');
  }
  assert.equal(logs.find(log => log.request_id === failedStreamId).status, 502, 'native SSE errors remain wire-transparent but fail Activity');
  assert.equal(log.caller_protocol, 'gemini'); assert.equal(log.upstream_protocol, 'gemini');
  assert.equal(log.upstream_model, 'gemini-4-hydrogen');
  assert.equal(log.input_tokens, 20); assert.equal(log.output_tokens, 8); assert.equal(log.cached_tokens, 4); assert.equal(log.finish_reason, 'STOP');
  assert.ok(!JSON.stringify(activity).includes('opaque-signature'), 'Activity never retains contents');
  // ACTIVITY-44..47: export actual native records, import into another empty
  // instance, then restart it to verify the on-disk round trip and deduplication.
  const exportedResponse = await request(`${base}/admin/activity/export?since=0`, { headers: { cookie } });
  assert.equal(exportedResponse.status, 200);
  assert.match(exportedResponse.headers.get('content-disposition'), /attachment; filename="yabane-activity-\d+\.json"/);
  assert.equal(exportedResponse.headers.get('cache-control'), 'no-store');
  const exported = await exportedResponse.json();
  assert.equal(exported.format, 'yabane-activity'); assert.equal(exported.version, 1);
  const exportedLog = exported.records.find(record => record.request_id === log.request_id);
  assert.deepEqual(exportedLog, log, 'native fields survive export exactly');
  assert.equal(exported.records.find(record => record.request_id === failedStreamId).status, 502);
  for (const secret of ['opaque-signature', 'provider-secret', key, otherKey, 'native stream failure']) {
    assert.ok(!JSON.stringify(exported).includes(secret), 'export excludes credentials, contents and Provider error text');
  }
  const summary = await admin('/admin/activity/export/preview?since=0');
  assert.equal(summary.records, exported.records.length);
  const duplicatePreview = await admin('/admin/activity/import/preview', 'POST', exported);
  assert.equal(duplicatePreview.imported, 0); assert.equal(duplicatePreview.duplicates, exported.records.length);
  const duplicateImport = await admin('/admin/activity/import', 'POST', exported);
  assert.equal(duplicateImport.imported, 0); assert.equal(duplicateImport.duplicates, exported.records.length);
  const destination = path.join(work, 'import-target'); await mkdir(destination);
  const importReservation = await listen((req, res) => res.end());
  const importBase = origin(importReservation); const importPort = importReservation.address().port;
  await new Promise(resolve => importReservation.close(resolve));
  const startImportTarget = async () => {
    importChild = spawn(binary, ['--addr', `127.0.0.1:${importPort}`], { cwd: destination, env: { PATH: process.env.PATH }, stdio: ['ignore', 'pipe', 'pipe'] });
    let importLog = ''; let spawnError;
    importChild.on('error', error => { spawnError = error; });
    for (const output of [importChild.stdout, importChild.stderr]) output.on('data', chunk => { importLog = (importLog + chunk).slice(-16000); });
    for (let i = 0; i < 100; i++) {
      if (spawnError) throw spawnError;
      if (importChild.exitCode !== null) throw new Error(`Import target exited: ${importLog}`);
      try { if ((await request(`${importBase}/healthz`)).ok) return; } catch { /* readiness polling */ }
      await pause(50);
    }
    throw new Error(`Import target did not become ready: ${importLog}`);
  };
  const stopImportTarget = async () => {
    const exited = once(importChild, 'exit'); importChild.kill('SIGTERM');
    const deadline = setTimeout(() => importChild.kill('SIGKILL'), 5000);
    try { await exited; } finally { clearTimeout(deadline); }
  };
  await startImportTarget();
  const importSetup = await request(`${importBase}/admin/setup`, { method: 'POST', ...json({ username: 'importer', email: 'importer@example.test', password: 'fixture-password' }) });
  assert.equal(importSetup.status, 204);
  let importCookie = importSetup.headers.get('set-cookie').split(';')[0];
  const targetAdmin = async (route, method = 'GET', body) => {
    const options = body === undefined ? {} : json(body);
    const response = await request(`${importBase}${route}`, { ...options, method, headers: { ...options.headers, cookie: importCookie } });
    assert.ok(response.ok, `${route}: ${response.status}`); return response.json();
  };
  const preview = await targetAdmin('/admin/activity/import/preview', 'POST', exported);
  assert.equal(preview.imported, exported.records.length); assert.equal(preview.duplicates, 0);
  const imported = await targetAdmin('/admin/activity/import', 'POST', exported);
  assert.equal(imported.imported, exported.records.length);
  const repeatedImport = await targetAdmin('/admin/activity/import', 'POST', exported);
  assert.equal(repeatedImport.imported, 0); assert.equal(repeatedImport.duplicates, exported.records.length);
  const importedLogs = await targetAdmin('/admin/activity/logs');
  const expectedImportedLog = { ...log, source_instance_id: exported.instance_id };
  assert.deepEqual(importedLogs.find(record => record.request_id === log.request_id), expectedImportedLog, 'import adds source identity while preserving native metadata');
  const sourceStats = await admin('/admin/activity/stats?since=0&providers=google&models=google/gemini-4-hydrogen');
  const targetStats = await targetAdmin('/admin/activity/stats?since=0&providers=google&models=google/gemini-4-hydrogen');
  for (const field of ['requests', 'successful', 'errors', 'input_tokens', 'output_tokens', 'cached_tokens', 'streaming']) {
    assert.equal(targetStats[field], sourceStats[field], `imported Gemini ${field} statistics match`);
  }
  await stopImportTarget(); await startImportTarget();
  // Browser sessions are process-local; authenticate again after restart.
  const login = await request(`${importBase}/admin/login`, { method: 'POST', ...json({ username: 'importer', password: 'fixture-password' }) });
  assert.equal(login.status, 204);
  importCookie = login.headers.get('set-cookie').split(';')[0];
  const restoredExport = await targetAdmin('/admin/activity/export?since=0');
  assert.deepEqual(restoredExport.records.find(record => record.request_id === log.request_id), expectedImportedLog, 'Gemini metadata survives import persistence and restart');
  assert.equal(restoredExport.records.length, exported.records.length);
  await stopImportTarget();
  console.log(`Gemini Activity export/import passed: ${exported.records.length} records, exact metadata, cross-instance import, duplicate prevention, statistics and restart persistence.`);
  catalogMode = 'repeat';
  const repeated = await request(`${base}/admin/providers/google/models/refresh`, { method: 'POST', headers: { cookie } });
  assert.equal(repeated.status, 502, 'repeated catalog tokens fail instead of looping');
  assert.deepEqual((await admin('/admin/providers')).find(provider => provider.id === 'google').discovered_models, ['gemini-4-hydrogen', 'google/namespaced'], 'discovery failure keeps last catalog');
  catalogMode = 'empty';
  await admin('/admin/providers/google/models/refresh', 'POST');
  assert.deepEqual((await admin('/admin/providers')).find(provider => provider.id === 'google').discovered_models, [], 'empty protobuf repeated field may be absent');
  console.log('Gemini native HTTP checks passed: byte transparency, signatures/tools/media, SSE, discovery pagination, authentication, routing, conversion, errors and usage.');
} finally {
  if (importChild?.pid && importChild.exitCode === null) {
    const exited = once(importChild, 'exit'); importChild.kill('SIGTERM'); const deadline = setTimeout(() => importChild.kill('SIGKILL'), 5000);
    try { await exited; } finally { clearTimeout(deadline); }
  }
  if (child?.pid && child.exitCode === null) {
    const exited = once(child, 'exit'); child.kill('SIGTERM'); const deadline = setTimeout(() => child.kill('SIGKILL'), 5000);
    try { await exited; } finally { clearTimeout(deadline); }
  }
  await Promise.all(servers.map(server => { server.closeAllConnections(); return new Promise(resolve => server.close(resolve)); }));
  await rm(work, { recursive: true, force: true });
}
