// SVC-62: real embedded assets, WCAG 2.1 A/AA rules and keyboard regressions.
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, rm } from 'node:fs/promises';
import http from 'node:http';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';
import { chromium, webkit } from 'playwright';
import { openConsoleView } from './console-view-helper.mjs';

const require = createRequire(import.meta.url);
const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
if (!process.argv[2]) {
  const build = spawnSync('cargo', ['build', '--locked'], {cwd: repo, stdio: 'inherit'});
  if (build.error) throw build.error;
  if (build.status !== 0) process.exit(build.status || 1);
}
const binary = path.resolve(process.argv[2] || path.join(repo, 'target/debug/yabane'));
const work = await mkdtemp(path.join(tmpdir(), 'yabane-accessibility-'));
const reservation = http.createServer();
reservation.listen(0, '127.0.0.1');
await once(reservation, 'listening');
const port = reservation.address().port;
await new Promise(resolve => reservation.close(resolve));
const base = `http://127.0.0.1:${port}`;
const upstream = http.createServer((request, response) => {
  response.setHeader('content-type', 'application/json');
  response.end(JSON.stringify(request.url.endsWith('/models')
    ? {object: 'list', data: [{id: 'model-one', object: 'model'}, {id: 'model-two', object: 'model'}]}
    : {id: 'accessibility', choices: [{message: {role: 'assistant', content: 'Fixture'}}], usage: {prompt_tokens: 10, completion_tokens: 5, total_tokens: 15}}));
});
upstream.listen(0, '127.0.0.1');
await once(upstream, 'listening');
const upstreamUrl = `http://127.0.0.1:${upstream.address().port}/v1`;
const child = spawn(binary, ['--addr', `127.0.0.1:${port}`], {cwd: work, env: {PATH: process.env.PATH}, stdio: ['ignore', 'pipe', 'pipe']});
let log = '';
child.on('error', error => { log += String(error); });
for (const stream of [child.stdout, child.stderr]) stream.on('data', chunk => { log = (log + chunk).slice(-16000); });
const failures = [];
let scans = 0;
let fixtureSeeded = false;
const views = ['home', 'providers', 'models', 'pricing', 'extensions', 'access', 'activity', 'management'];
async function audit(page, label, scope = null, extraTags = []) {
  await page.addScriptTag({path: require.resolve('axe-core/axe.min.js')});
  const result = await page.evaluate(async ({scope, extraTags}) => {
    await document.fonts.ready;
    const root = scope ? document.querySelector(scope) : document;
    return axe.run(root, {runOnly: {type: 'tag', values: ['wcag2a', 'wcag2aa', 'wcag21a', 'wcag21aa', ...extraTags]}});
  }, {scope, extraTags});
  scans++;
  console.log(`Scanned ${label}: ${result.violations.length} violations`);
  for (const violation of result.violations) {
    const failure = {label, rule: violation.id, nodes: violation.nodes.map(node => ({target: node.target, detail: node.failureSummary}))};
    failures.push(failure);
    console.log(JSON.stringify(failure, null, 2));
  }
}
async function checkFieldFocus(page, project, selector, frameSelector = selector) {
  const control = page.locator(selector);
  const frame = page.locator(frameSelector);
  await control.evaluate(element => element.blur());
  const before = await frame.boundingBox();
  await control.focus();
  const focused = await frame.evaluate(element => {
    const style = getComputedStyle(element);
    const rgb = value => (value.match(/[\d.]+/g) || []).slice(0, 3).map(Number);
    const luminance = color => rgb(color).map(value => {
      const channel = value / 255;
      return channel <= .04045 ? channel / 12.92 : ((channel + .055) / 1.055) ** 2.4;
    }).reduce((sum, value, index) => sum + value * [.2126, .7152, .0722][index], 0);
    // These fields sit on solid surfaces; follow transparent ancestors to that surface.
    let surface = element;
    while (getComputedStyle(surface).backgroundColor === 'rgba(0, 0, 0, 0)' && surface.parentElement) surface = surface.parentElement;
    const background = getComputedStyle(surface).backgroundColor;
    const border = parseFloat(style.borderTopWidth) >= 1 && style.borderTopStyle === 'solid';
    const edge = border ? style.borderTopColor : style.boxShadow.match(/rgba?\([^)]+\)[^,]*inset/)?.[0].match(/rgba?\([^)]+\)/)?.[0];
    const colors = edge ? [luminance(edge), luminance(background)].sort((a, b) => b - a) : [];
    return {
      active: element === document.activeElement || element.contains(document.activeElement),
      outline: style.outlineStyle !== 'none' && parseFloat(style.outlineWidth) > 0,
      shadow: style.boxShadow,
      contrast: colors.length ? (colors[0] + .05) / (colors[1] + .05) : 0,
    };
  });
  assert.equal(focused.active, true, `${selector}: keyboard focus`);
  assert.equal(focused.outline, false, `${selector}: duplicate outer focus outline`);
  assert.notEqual(focused.shadow, 'none', `${selector}: missing focus glow`);
  assert.ok(focused.contrast >= 3, `${selector}: focus edge contrast ${focused.contrast.toFixed(2)}:1`);
  const after = await frame.boundingBox();
  assert.equal(after.width, before.width, `${selector}: focus changes field width`);
  assert.equal(after.height, before.height, `${selector}: focus changes field height`);
  if (frameSelector !== selector) {
    assert.equal(await control.evaluate(element => getComputedStyle(element).boxShadow), 'none', `${selector}: nested focus glow`);
  }
  if (process.env.YABANE_UI_SCREENSHOT_DIR) await page.screenshot({path: path.join(process.env.YABANE_UI_SCREENSHOT_DIR, `${project.name}-${selector.replace(/[^a-z0-9]+/gi, '-')}-focus.png`)});
  if (project.engine === chromium) {
    await page.emulateMedia({forcedColors: 'active'});
    const fallback = await frame.evaluate(element => {
      const style = getComputedStyle(element);
      return {width: parseFloat(style.outlineWidth), style: style.outlineStyle};
    });
    assert.ok(fallback.width >= 2 && fallback.style !== 'none', `${selector}: focus lost when forced colors remove shadows`);
    await page.emulateMedia({forcedColors: 'none'});
  }
}
async function checkControlFocus(page, project, selector, frameSelector = selector) {
  const control = page.locator(selector).first();
  const frame = page.locator(frameSelector).first();
  const before = await frame.boundingBox();
  // Enter keyboard modality even when the preceding workflow used the pointer.
  await page.keyboard.press('Tab');
  await control.focus();
  const edge = await frame.evaluate(element => {
    const style = getComputedStyle(element);
    const luminance = color => (color.match(/[\d.]+/g) || []).slice(0, 3).map(Number).map(value => {
      const channel = value / 255;
      return channel <= .04045 ? channel / 12.92 : ((channel + .055) / 1.055) ** 2.4;
    }).reduce((sum, value, index) => sum + value * [.2126, .7152, .0722][index], 0);
    // Overlapping edges contrast with the surrounding surface, including
    // filled buttons and checked switches; dark heroes use a white edge.
    let surface = element.parentElement;
    while (getComputedStyle(surface).backgroundColor === 'rgba(0, 0, 0, 0)' && surface.parentElement) surface = surface.parentElement;
    const colors = [luminance(style.outlineColor), luminance(getComputedStyle(surface).backgroundColor)].sort((a, b) => b - a);
    return {
      active: element === document.activeElement || element.contains(document.activeElement) || element.previousElementSibling === document.activeElement,
      width: parseFloat(style.outlineWidth), style: style.outlineStyle,
      offset: parseFloat(style.outlineOffset), shadow: style.boxShadow,
      contrast: (colors[0] + .05) / (colors[1] + .05),
    };
  });
  assert.equal(edge.active, true, `${selector}: keyboard focus`);
  assert.equal(edge.style, 'solid', `${selector}: single solid focus edge`);
  assert.equal(edge.width, 3, `${selector}: thick focus edge`);
  assert.ok(edge.offset < 0, `${selector}: separated double border`);
  assert.ok(edge.contrast >= 3, `${selector}: focus contrast ${edge.contrast.toFixed(2)}:1`);
  assert.notEqual(edge.shadow, 'none', `${selector}: missing diffuse glow`);
  assert.doesNotMatch(edge.shadow, /inset|0px 0px 0px/, `${selector}: duplicate hard shadow ring`);
  const after = await frame.boundingBox();
  assert.equal(after.width, before.width, `${selector}: focus changes width`);
  assert.equal(after.height, before.height, `${selector}: focus changes height`);
  if (frameSelector !== selector) {
    assert.equal(await control.evaluate(element => getComputedStyle(element).outlineStyle), 'none', `${selector}: duplicate input outline`);
  }
  if (process.env.YABANE_UI_SCREENSHOT_DIR) await page.screenshot({path: path.join(process.env.YABANE_UI_SCREENSHOT_DIR, `${project.name}-${selector.replace(/[^a-z0-9]+/gi, '-')}-control-focus.png`)});
  if (project.engine === chromium) {
    await page.emulateMedia({forcedColors: 'active'});
    assert.equal(await frame.evaluate(element => getComputedStyle(element).outlineColor), await page.evaluate(() => {
      const sample = document.createElement('span');
      sample.style.color = 'Highlight';
      document.body.append(sample);
      const color = getComputedStyle(sample).color;
      sample.remove();
      return color;
    }), `${selector}: forced-colors system focus edge`);
    await page.emulateMedia({forcedColors: 'none'});
  }
}
async function checkDecorativeMotion(page, selector) {
  await page.emulateMedia({reducedMotion: 'no-preference'});
  const samples = await page.locator(selector).evaluateAll(elements => elements.map(element => {
    const animation = element.getAnimations()[0];
    if (!animation) return {name: element.classList.value, missing: true};
    const timing = animation.effect.getComputedTiming();
    animation.pause();
    const snapshot = () => {
      const style = getComputedStyle(element);
      return [style.transform, style.strokeDashoffset].join(' ');
    };
    animation.currentTime = 0;
    const start = snapshot();
    animation.currentTime = timing.endTime - 1;
    const nearEnd = snapshot();
    animation.finish();
    const end = snapshot();
    animation.currentTime = timing.endTime + 1000;
    return {name: animation.animationName, duration: timing.endTime, fill: timing.fill, easing: getComputedStyle(element).animationTimingFunction, start, nearEnd, end, settled: snapshot()};
  }));
  assert.ok(samples.length >= 2, `${selector}: missing decorative motion fixtures`);
  for (const sample of samples) {
    assert.ok(!sample.missing, `${sample.name}: missing animation`);
    assert.ok(sample.duration <= 5000, `${sample.name}: motion exceeds five seconds`);
    assert.equal(sample.fill, 'forwards', `${sample.name}: endpoint must persist`);
    assert.equal(sample.easing, 'ease-out', `${sample.name}: must decelerate into rest`);
    assert.notEqual(sample.start, sample.end, `${sample.name}: fixture did not move`);
    const values = value => (value.match(/-?[\d.]+/g) || []).map(Number);
    const end = values(sample.end);
    assert.ok(values(sample.nearEnd).every((value, index) => Math.abs(value - end[index]) < .01), `${sample.name}: jumps at animation completion`);
    assert.equal(sample.settled, sample.end, `${sample.name}: snaps back after completion`);
  }
  await page.emulateMedia({reducedMotion: 'reduce'});
  assert.equal(await page.locator(selector).evaluateAll(elements => elements.flatMap(element => element.getAnimations()).length), 0, `${selector}: ignores reduced motion`);
}
async function noOverflow(page, label) {
  assert.equal(await page.evaluate(() => document.documentElement.scrollWidth > innerWidth + 1), false, `${label}: horizontal overflow`);
}
try {
  let ready = false;
  for (let attempt = 0; attempt < 100; attempt++) {
    if (child.exitCode !== null) throw new Error(`Server exited: ${log}`);
    try { ready = (await fetch(`${base}/healthz`, {signal: AbortSignal.timeout(500)})).ok; } catch { /* Startup readiness polling. */ }
    if (ready) break;
    await new Promise(resolve => setTimeout(resolve, 50));
  }
  assert.ok(ready, log);
  for (const project of [
    {name: 'chrome-desktop', engine: chromium, launch: {channel: process.env.YABANE_BROWSER_CHANNEL || 'chrome'}, width: 1440, height: 900},
    {name: 'webkit-320', engine: webkit, launch: {}, width: 320, height: 800},
  ]) {
    const browser = await project.engine.launch({...project.launch, headless: true});
    try {
      const context = await browser.newContext({viewport: {width: project.width, height: project.height}, reducedMotion: 'reduce'});
      // Retain the real periodic callback for deterministic pause/resume testing.
      await context.addInitScript(() => {
        const original = window.setInterval;
        window.setInterval = (callback, delay, ...args) => {
          if (delay === 30000) window.__liveRefreshTick = callback;
          return original(callback, delay, ...args);
        };
      });
      const page = await context.newPage();
      const errors = [];
      page.on('pageerror', error => {
        errors.push(error.stack || error.message);
        console.error(`${project.name}: browser error at ${page.url()}: ${error.stack || error.message}`);
      });
      page.on('requestfailed', request => console.error(`${project.name}: failed request ${request.method()} ${request.url()}: ${request.failure()?.errorText}`));
      await page.goto(base);
      await page.locator('#login-screen').waitFor({state: 'visible'});
      await audit(page, `${project.name}: ${project.name === 'chrome-desktop' ? 'setup' : 'login'}`);
      await checkFieldFocus(page, project, '#login-form [name="username"]');
      await checkFieldFocus(page, project, '#login-form [name="password"]', '#login-form .password-input');
      await checkControlFocus(page, project, '#login-form .login-submit');
      await checkDecorativeMotion(page, '.auth-facets,.auth-arrows');
      await page.locator('.skip-link').focus();
      await page.keyboard.press('Enter');
      assert.equal(await page.evaluate(() => document.activeElement.id), 'login-title');
      const auth = await context.request.post(`${base}/admin/${project.name === 'chrome-desktop' ? 'setup' : 'login'}`, {data: {username: 'accessibility', email: 'accessibility@example.test', password: 'fixture-password'}});
      assert.equal(auth.status(), 204);
      await page.reload();
      await page.waitForFunction(() => !document.querySelector('#admin-app').hidden && endpointTypes.length > 0);
      // Safari's default keyboard mode reaches links with Option+Tab.
      await page.keyboard.press(project.engine === webkit ? 'Alt+Tab' : 'Tab');
      assert.equal(await page.locator('.skip-link').evaluate(element => element === document.activeElement), true);
      await page.keyboard.press('Enter');
      assert.equal(await page.evaluate(() => document.activeElement.matches('main h1')), true);
      if (await page.locator('#settings-search').isVisible()) await checkFieldFocus(page, project, '#settings-search', '.topbar .search');
      await checkControlFocus(page, project, '#account-menu');
      await checkDecorativeMotion(page, '.console-backdrop .backdrop-facets,.console-backdrop .backdrop-arrows');
      await page.emulateMedia({reducedMotion: 'no-preference'});
      const longAnimations = await page.evaluate(() => document.getAnimations().filter(animation => {
        const timing = animation.effect.getComputedTiming();
        return timing.endTime > 5000;
      }).map(animation => animation.animationName));
      assert.deepEqual(longAnimations, [], `${project.name}: decorative motion exceeds five seconds`);
      await page.emulateMedia({reducedMotion: 'reduce'});
      assert.equal(await page.evaluate(() => document.getAnimations().length), 0, `${project.name}: reduced motion`);
      await page.locator('#account-menu').click();
      await audit(page, `${project.name}: account controls`);
      await page.keyboard.press('Escape');
      assert.equal(await page.locator('#account-menu').evaluate(element => element === document.activeElement), true);
      await page.locator('#account-menu').click();
      await page.locator('#open-profile').click();
      await page.keyboard.press('Escape');
      await page.waitForFunction(() => document.activeElement === document.querySelector('#account-menu'));
      for (const view of views) {
        await openConsoleView(page, view);
        await audit(page, `${project.name}: ${view}`);
        await noOverflow(page, `${project.name}: ${view}`);
      }
      await openConsoleView(page, 'providers');
      await page.locator('#open-provider').focus();
      await page.keyboard.press('Enter');
      await audit(page, `${project.name}: provider step 1`);
      await checkFieldFocus(page, project, '#display-name');
      await checkControlFocus(page, project, '#provider-dialog .close-dialog');
      await checkControlFocus(page, project, '#next-step');
      await page.locator('#display-name').fill('Accessible fixture');
      await page.locator('#next-step').click();
      await audit(page, `${project.name}: provider step 2`, '#provider-dialog', ['wcag22aa']);
      await checkControlFocus(page, project, '#api-mode-switch [role="tab"]');
      await checkControlFocus(page, project, '#api-type-choices input', '#api-type-choices .choice');
      await checkControlFocus(page, project, '#openai-surface-box .surface-option');
      await checkControlFocus(page, project, '#requires-credential', '#provider-dialog .animated-checkbox');
      await checkControlFocus(page, project, '#previous-step');
      const modeTabs = page.locator('#api-mode-switch [role="tab"]');
      await modeTabs.first().focus();
      await page.keyboard.press('ArrowRight');
      assert.equal(await modeTabs.nth(1).getAttribute('aria-selected'), 'true', 'provider-dialog: mode tab arrow selection');
      assert.equal(await modeTabs.nth(1).evaluate(tab => tab === document.activeElement), true, 'provider-dialog: mode tab arrow focus');
      await audit(page, `${project.name}: provider step 2 integrations`, '#provider-dialog', ['wcag22aa']);
      await modeTabs.first().click();
      await page.keyboard.press('Escape');
      await page.locator('#provider-dialog').waitFor({state: 'hidden'});
      await page.waitForFunction(() => document.activeElement === document.querySelector('#open-provider'));
      // Pointer activation in WebKit need not focus the clicked button.
      await page.evaluate(() => focusPageHeading());
      await page.locator('#open-provider').click();
      await page.keyboard.press('Escape');
      await page.waitForFunction(() => document.activeElement === document.querySelector('#open-provider'));
      // A saved form can replace the opener while its dialog is still open.
      await page.evaluate(() => {
        const opener = document.createElement('button');
        document.querySelector('main').append(opener);
        opener.focus();
        showDialog(document.querySelector('#provider-dialog'), opener);
        opener.remove();
        document.querySelector('#provider-dialog').close();
      });
      await page.waitForFunction(() => document.activeElement.matches('main h1'));
      // Audit every static dialog as well as initialized workflows below.
      const dialogs = await page.locator('dialog').evaluateAll(nodes => nodes.map(node => node.id));
      for (const id of dialogs) {
        await page.evaluate(id => showDialog(document.getElementById(id)), id);
        const wcag22Dialogs = ['provider-dialog', 'endpoint-dialog', 'help-dialog', 'route-dialog'];
        await audit(page, `${project.name}: ${id}`, wcag22Dialogs.includes(id) ? `#${id}` : null, wcag22Dialogs.includes(id) ? ['wcag22aa'] : []);
        if (id === 'about-dialog') {
          await checkDecorativeMotion(page, '.about-facets,.about-arrows');
          await checkControlFocus(page, project, '#about-dialog .close-about');
        }
        const tabs = page.locator(`#${id} [role="tablist"]:visible [role="tab"]`);
        if (await tabs.count() > 1) {
          await checkControlFocus(page, project, `#${id} [role="tablist"]:visible [role="tab"]`);
          await page.keyboard.press('ArrowRight');
          assert.equal(await tabs.nth(1).getAttribute('aria-selected'), 'true', `${id}: arrow selection`);
          assert.equal(await tabs.nth(1).evaluate(tab => tab === document.activeElement), true, `${id}: arrow focus`);
          await audit(page, `${project.name}: ${id} second tab`, wcag22Dialogs.includes(id) ? `#${id}` : null, wcag22Dialogs.includes(id) ? ['wcag22aa'] : []);
        }
        await page.evaluate(id => document.getElementById(id).close(), id);
      }
      if (!fixtureSeeded) {
        const api = context.request;
        assert.ok((await api.post(`${base}/admin/providers`, {data: {id: 'accessibility', name: 'Accessibility fixture', endpoint: {id: 'primary', api_type: 'openai_compatible', base_url: upstreamUrl, requires_credential: true, credential_secret: 'fixture-secret'}}})).ok());
        assert.ok((await api.post(`${base}/admin/providers/accessibility/models/refresh`)).ok());
        assert.ok((await api.post(`${base}/admin/routes`, {data: {pattern: 'accessible-route', targets: [{provider_id: 'accessibility', endpoint_id: 'primary', credential_id: 'default', upstream_model: 'model-one', weight: 100}]}})).ok());
        assert.ok((await api.patch(`${base}/admin/pricing`, {data: {models: {'model-one': {input_per_million: 1, output_per_million: 2}}}})).ok());
        const keyResponse = await api.post(`${base}/admin/auth/keys`, {data: {note: 'Accessibility fixture', provider_ids: []}});
        assert.ok(keyResponse.ok());
        const key = await keyResponse.json();
        assert.ok((await api.post(`${base}/v1/chat/completions`, {headers: {authorization: `Bearer ${key.secret}`}, data: {model: 'accessible-route', messages: [{role: 'user', content: 'Fixture'}]}})).ok());
        fixtureSeeded = true;
      }
      await page.reload();
      await page.waitForFunction(() => !document.querySelector('#admin-app').hidden && endpointTypes.length > 0);
      for (const view of views) {
        await openConsoleView(page, view);
        await audit(page, `${project.name}: populated ${view}`);
        await noOverflow(page, `${project.name}: populated ${view}`);
      }
      await openConsoleView(page, 'providers');
      await page.locator('.provider-list-item').first().click();
      await page.locator('.endpoint-card').waitFor();
      await audit(page, `${project.name}: Provider detail`);
      await checkControlFocus(page, project, '#provider-detail .add-credential');
      await checkControlFocus(page, project, '#provider-detail .credential-actions summary');
      await page.locator('.browse-provider-models').click();
      await audit(page, `${project.name}: Provider catalog`);
      await checkFieldFocus(page, project, '#provider-detail .model-filter input', '#provider-detail .model-filter');
      await page.locator('.edit-provider-options').click();
      await page.locator('.add-default-body-field').click();
      await checkFieldFocus(page, project, '#default-body-rows textarea');
      await page.locator('.add-default-header').click();
      await page.locator('#default-header-rows .defaults-name').last().fill('authorization');
      await page.locator('#default-header-rows .defaults-value').last().fill('fixture');
      await page.waitForFunction(() => document.querySelector('#default-header-rows .row-error').textContent.length > 0);
      assert.equal(await page.locator('#default-header-rows .row-error').last().getAttribute('role'), 'alert');
      await audit(page, `${project.name}: request-default validation`);
      await page.keyboard.press('Escape');
      await page.locator('.add-credential').click();
      await audit(page, `${project.name}: add credential`);
      await page.keyboard.press('Escape');
      await openConsoleView(page, 'models');
      await page.evaluate(() => openRouteDialog(modelRoutes[0]));
      await audit(page, `${project.name}: populated route editor`, '#route-dialog', ['wcag22aa']);
      await page.locator('#route-dialog .route-provider .picker-trigger').first().focus();
      await page.keyboard.press('ArrowDown');
      await page.locator('#route-dialog [role="listbox"]:visible').waitFor();
      await audit(page, `${project.name}: destination picker`);
      assert.equal(await page.evaluate(() => document.activeElement.getAttribute('role')), 'option');
      await page.keyboard.press('Enter');
      await page.locator('#add-route-target').click();
      await audit(page, `${project.name}: second route destination`, '#route-dialog', ['wcag22aa']);
      const duplicateIds = await page.evaluate(() => {
        const ids = [...document.querySelectorAll('[id]')].map(element => element.id);
        return ids.filter((id, index) => ids.indexOf(id) !== index);
      });
      assert.deepEqual(duplicateIds, [], `${project.name}: duplicate accessibility IDs`);
      await page.keyboard.press('Escape');
      await openConsoleView(page, 'pricing');
      await page.locator('#open-pricing-editor').click();
      await audit(page, `${project.name}: price editor`);
      await checkControlFocus(page, project, '.pricing-target-options input', '.pricing-target-options label');
      await page.locator('#cancel-pricing-edit').click();
      // GEMINI-06: protocol selection must generate a native Pi/Shell setup,
      // and fixed-surface agents must not offer Gemini native wire selection.
      await page.evaluate(() => openHelp());
      await page.locator('#help-protocol-segmented [data-help-protocol="gemini"]').click();
      const geminiConfig = JSON.parse(await page.locator('#help-pi-code').textContent());
      assert.equal(geminiConfig.providers.yabane.api, 'google-generative-ai');
      assert.equal(geminiConfig.providers.yabane.baseUrl, `${base}/v1`);
      assert.equal(geminiConfig.providers.yabane.models[0].id, await page.locator('#help-model').inputValue());
      await page.locator('#help-agent-choices input[value="codex"]').check();
      assert.equal(await page.locator('#help-protocol-segmented').isVisible(), false);
      assert.equal(await page.locator('#help-protocol-code').textContent(), 'POST /v1/responses');
      await page.locator('#help-agent-choices input[value="claude"]').check();
      assert.equal(await page.locator('#help-protocol-segmented').isVisible(), false);
      assert.equal(await page.locator('#help-protocol-code').textContent(), 'POST /v1/messages');
      await page.locator('#help-agent-choices input[value="pi"]').check();
      assert.equal(await page.locator('#help-protocol-segmented').isVisible(), true);
      await audit(page, `${project.name}: Gemini native guide`, '#help-dialog', ['wcag22aa']);
      await noOverflow(page, `${project.name}: Gemini native guide`);
      await page.locator('#help-dialog [data-help-tab="curl"]').click();
      assert.match(await page.locator('#help-curl-code').textContent(), /\/v1\/models\/.+:generateContent/);
      assert.match(await page.locator('#help-curl-code').textContent(), /x-goog-api-key/);
      await page.locator('#help-protocol-segmented [data-help-protocol="openai"]').click();
      assert.equal(JSON.parse(await page.locator('#help-pi-code').textContent()).providers.yabane.api, 'openai-completions');
      await page.keyboard.press('Escape');
      await openConsoleView(page, 'access');
      await checkControlFocus(page, project, '#auth-enabled', '.switch-label:has(#auth-enabled) .switch-track');
      await openConsoleView(page, 'activity');
      await checkControlFocus(page, project, '#activity-range-trigger');
      await page.locator('#recent-activity-logs .activity-request-row').first().click();
      await audit(page, `${project.name}: populated Activity detail`);
      await page.keyboard.press('Escape');
      await page.locator('#activity-range-trigger').click();
      await audit(page, `${project.name}: Activity range picker`);
      await page.keyboard.press('Escape');
      await page.locator('#activity-filter-trigger').click();
      await audit(page, `${project.name}: Activity filters`);
      await checkControlFocus(page, project, '.activity-filter-option input', '.activity-filter-option .activity-filter-check');
      await page.keyboard.press('Escape');
      await page.locator('.show-request-explorer').click();
      assert.equal(await page.locator('[data-activity-tab="requests"]').getAttribute('tabindex'), '0');
      assert.equal(await page.locator('[data-activity-tab="overview"]').getAttribute('tabindex'), '-1');
      await page.locator('#activity-logs .activity-request-row').first().waitFor();
      await audit(page, `${project.name}: request explorer`);
      await page.evaluate(() => document.querySelector('#pause-live-updates').click());
      assert.equal(await page.locator('#pause-live-updates').getAttribute('aria-pressed'), 'true');
      const pausedRequests = await page.evaluate(() => {
        let calls = 0;
        const originalFetch = window.fetch;
        window.fetch = (...args) => { calls++; return originalFetch(...args); };
        try { window.__liveRefreshTick(); return calls; }
        finally { window.fetch = originalFetch; }
      });
      assert.equal(pausedRequests, 0);
      // ACTIVITY-35 / SVC-62: the real resume click must return a refresh that
      // includes the explorer, not just overview response headers. Hold the
      // explorer at an explicit reached/release gate; no timing guess proves it.
      const explorerReached = Promise.withResolvers();
      const releaseExplorer = Promise.withResolvers();
      const explorerRoute = '**/admin/activity/logs/page?*';
      await page.route(explorerRoute, async route => {
        explorerReached.resolve();
        await releaseExplorer.promise;
        await route.continue();
      });
      const explorerRequest = page.waitForRequest(request => request.url().includes('/admin/activity/logs/page?'));
      const resumed = page.evaluate(async () => {
        const originalRefresh = window.refreshVisibleView;
        let completion;
        window.__resumeRefreshComplete = false;
        window.refreshVisibleView = (...args) => (completion = originalRefresh(...args));
        try {
          document.querySelector('#pause-live-updates').click();
          if (!completion || typeof completion.then !== 'function') throw new Error('Resume did not return its refresh promise');
          await completion;
          window.__resumeRefreshComplete = true;
        } finally {
          window.refreshVisibleView = originalRefresh;
        }
      });
      // Observe an early rejection even while the request gate is being reached.
      resumed.catch(() => {});
      try {
        await explorerRequest;
        await explorerReached.promise;
        assert.equal(await page.locator('#pause-live-updates').getAttribute('aria-pressed'), 'false');
        assert.equal(await page.evaluate(() => window.__resumeRefreshComplete), false, `${project.name}: refresh completed before its explorer response`);
      } finally {
        releaseExplorer.resolve();
        await resumed;
        await page.unroute(explorerRoute);
      }
      assert.equal(await page.evaluate(() => window.__resumeRefreshComplete), true);
      assert.ok(await page.locator('#activity-logs .activity-request-row').count());
      await page.evaluate(() => { delete window.__resumeRefreshComplete; });
      await page.goto(`${base}/docs`);
      await page.locator('.docs-op').first().waitFor();
      await audit(page, `${project.name}: docs`);
      await noOverflow(page, `${project.name}: docs`);
      await page.locator('.docs-op[data-method="post"]').first().click();
      await audit(page, `${project.name}: docs operation`);
      await checkControlFocus(page, project, '.docs-op.active');
      await checkFieldFocus(page, project, '#docs-body');
      await noOverflow(page, `${project.name}: docs operation`);
      assert.deepEqual(errors, [], `${project.name}: browser errors`);
      await context.close();
    } finally { await browser.close(); }
  }
  assert.deepEqual(failures, [], JSON.stringify(failures, null, 2));
  console.log(`Accessibility passed: ${scans} WCAG 2.1 A/AA axe scans, desktop Chrome and 320px WebKit, populated workflows, keyboard navigation, modal focus return and live-update pause.`);
} finally {
  upstream.closeAllConnections();
  await new Promise(resolve => upstream.close(resolve));
  if (child.pid && child.exitCode === null) { const exited = once(child, 'exit'); child.kill('SIGTERM'); await exited; }
  await rm(work, {recursive: true, force: true});
}
