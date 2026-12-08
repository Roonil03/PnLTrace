import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { existsSync } from 'node:fs';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { setTimeout } from 'node:timers/promises';

const viewer = new URL('../priv/viewer/', import.meta.url);
const assets = {
  '/': ['index.html', 'text/html'],
  '/app.js': ['dist/app.js', 'text/javascript'],
  '/app.css': ['dist/app.css', 'text/css'],
  '/terrain.svg': ['terrain.svg', 'image/svg+xml']
};

const instrument = 'TEST-SCRIP';
const strategy = 'TEST-STRATEGY';
const signal = 'TEST-SIGNAL';
const fillId = index => `test-fill-${String(index).padStart(2, '0')}`;
const snapshotId = 'f'.repeat(64);
const snapshotPath = `/api/snapshots/${snapshotId}`;
const components = {
  position_pnl: '0', signal_pnl: '0', execution_pnl: '0', fees: '0',
  net_execution_pnl: '0', explained_pnl: '0'
};
const identity = { instrument, strategy, signal };
const fills = Array.from({ length: 27 }, (_, i) => ({
  ...identity, ...components, fill_id: fillId(i + 1), quantity: '1', fill_price: '100', reference_price: '100'
}));
const position = {
  ...identity, ...components, opening_quantity: '0', opening_mark: '100', closing_quantity: '27', closing_mark: '100'
};
const trading = {
  components, explained_pnl: '0', fill_count: '27', gross_buy_value: '2700', gross_sell_value: '0', execution_bps: '0.00'
};
const scrip = { ...trading, instrument };
const inactive = { ...trading, instrument: 'OTHER-SCRIP', fill_count: '0', gross_buy_value: '0' };
const totals = { recorded_pnl: '0', explained_pnl: '0', residual: '0' };
const snapshot = {
  metadata: { snapshot_id: snapshotId, currency: 'USD', calculation_version: '1' },
  summary: {
    ...trading, ...totals, by_scrip: [scrip, inactive], by_strategy: [{ ...trading, strategy }],
    best_scrip: scrip, worst_scrip: scrip
  },
  result: { fills, positions: [position, { ...position, instrument: inactive.instrument }],
    signals: [{ ...components, strategy, signal }] }
};
const movement = (left = '0', right = '0') => ({ left, right, delta: String(BigInt(right) - BigInt(left)) });
const preview = { reference_price: '110', comparison: { movements: {
  recorded_pnl: movement(), explained_pnl: movement(), residual: movement(),
  components: { signal_pnl: movement('0', '-10'), execution_pnl: movement('0', '10') }
} } };

async function until(check, message) {
  const deadline = Date.now() + 8_000;
  while (Date.now() < deadline) {
    if (await check()) return;
    await setTimeout(50);
  }
  assert.fail(message);
}

async function startViewer(t) {
  const responses = [];
  const files = new Map(await Promise.all(Object.entries(assets).map(async ([path, [file, type]]) =>
    [path, { body: await readFile(new URL(file, viewer)), type }])));
  const server = createServer(async (req, res) => {
    const file = files.get(req.url);
    if (file) {
      res.writeHead(200, { 'Content-Type': file.type }).end(file.body);
      return;
    }
    let status = 404;
    let data = { error: 'Unknown test route' };
    if (req.url === '/api/snapshots') {
      status = 200;
      data = { snapshots: [{ id: snapshotId, created_at: '2026-01-01T00:00:00Z' }] };
    } else if (req.url === snapshotPath) {
      // The test releases each response after observing the actual pending DOM.
      const reply = Promise.withResolvers();
      responses.push(reply.resolve);
      ({ status, data } = await reply.promise);
    } else if (req.url === `${snapshotPath}/preview` && req.method === 'POST') {
      let body = '';
      for await (const chunk of req) body += chunk;
      const { fill_id, reference_price } = JSON.parse(body);
      if (fill_id === fillId(1) && reference_price === '110') {
        status = 200;
        data = preview;
      }
    }
    res.writeHead(status, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' }).end(JSON.stringify(data));
  });
  server.listen(0, '127.0.0.1');
  t.after(() => {
    server.close();
    server.closeAllConnections();
  });
  await once(server, 'listening');
  return { url: `http://127.0.0.1:${server.address().port}/`, responses };
}

async function startBrowser(t) {
  const windowsBrowser = ['C:/Program Files/Google/Chrome/Application/chrome.exe',
    'C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe'].find(existsSync);
  const executable = process.env.PNLTRACE_BROWSER ?? (process.platform === 'win32' ? windowsBrowser : 'google-chrome');
  assert.ok(executable, 'Install Chrome or set PNLTRACE_BROWSER to the browser executable.');
  const profile = await mkdtemp(join(tmpdir(), 'pnltrace-browser-'));
  const browser = spawn(executable, ['--headless', '--disable-extensions', '--no-first-run', '--window-size=1280,900',
    '--remote-debugging-port=0', `--user-data-dir=${profile}`, 'about:blank'], {
    stdio: ['ignore', 'ignore', 'pipe'], windowsHide: true
  });
  let launchError;
  let startupLog = '';
  let socket;
  browser.once('error', error => { launchError = error; });
  browser.stderr.on('data', data => { startupLog = (startupLog + data).slice(-4000); });
  t.after(async () => {
    if (socket?.readyState === WebSocket.OPEN) {
      socket.send(JSON.stringify({ id: -1, method: 'Browser.close' }));
      socket.close();
    }
    if (browser.pid && browser.exitCode === null && browser.signalCode === null) {
      const exited = once(browser, 'exit');
      await Promise.race([exited, setTimeout(1_500, undefined, { ref: false })]);
      if (browser.exitCode === null && browser.signalCode === null) {
        browser.kill();
        await exited;
      }
    }
    await rm(profile, { recursive: true, force: true, maxRetries: 8, retryDelay: 100 });
  });
  let port;
  await until(async () => {
    if (launchError) throw launchError;
    assert.equal(browser.exitCode, null, `Chromium exited before opening a debugging port. ${startupLog}`);
    try {
      [port] = (await readFile(join(profile, 'DevToolsActivePort'), 'utf8')).split(/\r?\n/u);
      return Boolean(port);
    } catch (error) {
      if (error.code !== 'ENOENT') throw error;
      return false;
    }
  }, 'Chromium did not open a debugging port.');
  const targets = await (await fetch(`http://127.0.0.1:${port}/json/list`, { signal: AbortSignal.timeout(5_000) })).json();
  socket = new WebSocket(targets.find(target => target.type === 'page').webSocketDebuggerUrl);
  await once(socket, 'open');
  let nextId = 0;
  const calls = new Map();
  socket.addEventListener('message', event => {
    const message = JSON.parse(event.data);
    const finish = calls.get(message.id);
    if (!finish) return;
    calls.delete(message.id);
    if (message.error) finish.reject(new Error(message.error.message));
    else finish.resolve(message.result);
  });
  async function send(method, params = {}) {
    const id = ++nextId;
    const response = Promise.withResolvers();
    calls.set(id, response);
    socket.send(JSON.stringify({ id, method, params }));
    return response.promise;
  }
  async function evaluate(fn, ...args) {
    const expression = `(${fn})(...${JSON.stringify(args)})`;
    const { result, exceptionDetails } = await send('Runtime.evaluate', { expression, returnByValue: true });
    if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
    return result.value;
  }
  const click = (selector, index = 0) => evaluate((css, i) => document.querySelectorAll(css)[i].click(), selector, index);
  return { send, evaluate, click };
}

test('packaged viewer preserves drill history, retry focus, and benchmark context', { timeout: 50_000 }, async t => {
  const { url, responses } = await startViewer(t);
  const { send, evaluate, click } = await startBrowser(t);
  const retry = '#view [data-retry-snapshot]';
  const rowLink = '#view tbody .row-link';
  const crumb = '#breadcrumbs a';
  const activeText = () => evaluate(() => document.activeElement.textContent.trim());
  const heading = () => evaluate(() => document.querySelector('h1').textContent);
  const waitHeading = expected => until(async () => await heading() === expected, `Missing heading ${expected}`);
  const waitRetry = () => until(() => evaluate(css => Boolean(document.querySelector(css)), retry), 'Missing retry control');

  async function respond(index, status, data) {
    await until(() => responses.length > index, `Missing snapshot request ${index + 1}`);
    assert.equal(await evaluate(() => document.querySelector('#view').getAttribute('aria-busy')), 'true');
    assert.equal(await evaluate(() => document.querySelector('#loading-status').textContent), 'Opening snapshot…');
    responses[index]({ status, data });
  }
  async function enter() {
    const key = { key: 'Enter', code: 'Enter', windowsVirtualKeyCode: 13 };
    await send('Input.dispatchKeyEvent', { ...key, type: 'keyDown', text: '\r' });
    await send('Input.dispatchKeyEvent', { ...key, type: 'keyUp' });
  }

  await send('Page.navigate', { url });
  const error = { error: 'Test snapshot temporarily unavailable' };
  await respond(0, 503, error);
  await waitRetry();
  await evaluate(css => document.querySelector(css).focus(), retry);
  await enter();
  await until(async () => await activeText() === 'Opening snapshot…', 'The snapshot opening state did not receive focus');
  await respond(1, 503, error);
  await waitRetry();
  assert.equal(await evaluate(css => document.activeElement.matches(css), retry), true);
  await enter();
  await evaluate(() => document.querySelector('#snapshot').focus());
  await respond(2, 503, error);
  await waitRetry();
  assert.equal(await evaluate(() => document.activeElement.id), 'snapshot');
  await evaluate(css => document.querySelector(css).focus(), retry);
  await enter();
  await respond(3, 200, snapshot);
  await until(() => evaluate(() => Boolean(document.querySelector('.rank-grid'))), 'Missing overview');
  assert.equal(await evaluate(() => document.activeElement.id), 'page-title');
  assert.equal(await evaluate(() => document.querySelector('.rank-grid dt').textContent), 'All 2 scrips tied');

  for (const [page, group, label] of [['scrips', instrument, 'Scrip'], ['strategies', strategy, 'Strategy'],
    ['signals', signal, 'Signal']]) {
    await click(`.view-nav a[href="#${page}"]`);
    await evaluate(value => {
      const filter = document.querySelector('#filter-rows');
      filter.value = value;
      filter.dispatchEvent(new Event('input'));
    }, group);
    await click(rowLink);
    await waitHeading(`${label} ${group}`);
    await click('#view .pagination .next');
    await click(rowLink);
    await waitHeading(`Fill ${fillId(26)}`);
    assert.equal(await evaluate(() => document.title), 'Fill detail · PnLTrace');
    assert.equal(await evaluate(() => location.href), `${url}#fills`);
    assert.equal(await evaluate(() => typeof history.state), 'string');
    assert.doesNotMatch(await evaluate(() => history.state), new RegExp([group, fillId(26), snapshotId].join('|'), 'u'));
    assert.equal(await evaluate(() => document.querySelector('meta[name="description"]').content),
      'Trace execution, fees and signal P&L to individual trades.');
    await evaluate(() => history.back());
    await waitHeading(`${label} ${group}`);
    assert.match(await activeText(), new RegExp(fillId(26), 'u'));
    assert.equal(await evaluate(() => document.querySelector('.pagination .table-total').textContent), '26–27 of 27');
    await evaluate(() => history.forward());
    await waitHeading(`Fill ${fillId(26)}`);
    assert.match(await evaluate(css => document.querySelector(css).textContent, crumb), new RegExp(`${label} details`, 'u'));
    await click(crumb);
    await waitHeading(`${label} ${group}`);
    await click(rowLink, 1);
    await waitHeading(`Fill ${fillId(27)}`);
    await click(crumb);
    await waitHeading(`${label} ${group}`);
    assert.match(await activeText(), new RegExp(fillId(27), 'u'));
    await click(crumb);
    await until(() => evaluate(value => document.querySelector('#filter-rows')?.value === value, group), 'Lost list filter');
    assert.match(await activeText(), new RegExp(group, 'u'));
  }

  await click('.view-nav a[href="#fills"]');
  await click(rowLink);
  await click('#view .detail-heading button');
  await waitHeading('Benchmark preview');
  assert.equal(await evaluate(() => {
    const position = id => document.getElementById(id).getBoundingClientRect();
    const fill = position('benchmark-fill');
    const price = position('benchmark-price');
    return fill.top === price.top && fill.height === price.height;
  }), true);
  await evaluate(() => { document.querySelector('#benchmark-price').value = '110'; });
  await click('#view .form-footer button');
  await until(() => evaluate(() => Boolean(document.querySelector('.preview-output table'))), 'Missing benchmark result');
  assert.equal(await evaluate(() => document.querySelector('.preview-output thead th:last-child').textContent),
    'Preview minus saved (USD)');
  assert.equal(await evaluate(() => {
    const color = selector => getComputedStyle(document.querySelector(selector)).backgroundColor;
    return color('.preview-output tbody tr:nth-child(4)') === color('.preview-output tbody tr:nth-child(5)');
  }), true);
  await click(crumb);
  await waitHeading(`Fill ${fillId(1)}`);
  assert.equal(await activeText(), 'Preview benchmark');
});

test('reviewer can trace missing and observed markouts back to a fill', { timeout: 30_000 }, async t => {
  const { url, responses } = await startViewer(t);
  const { send, evaluate, click } = await startBrowser(t);
  const data = structuredClone(snapshot);
  const quote = {quote_id: 'q-7', time_ms: '100', price: '100', source: 'Synthetic A'};
  const fill = {...fills[0], decision_ms: '100', arrival_ms: '101', fill_ms: '105',
    decision_quote: {status: 'ok', quote}, arrival_quote: {status: 'ok', quote},
    decision_to_arrival_pnl: '0', arrival_to_fill_pnl: '0', unattributed_execution_pnl: '0',
    markouts: {
      '100': {status: 'ok', quote: {...quote, quote_id: 'q-after', time_ms: '205', price: '107'}, pnl: '7'},
      '1000': {status: 'stale', quote: {...quote, quote_id: 'q-after', time_ms: '205', price: '107'}, pnl: null},
      '5000': {status: 'stale', quote: {...quote, quote_id: 'q-after', time_ms: '205', price: '107'}, pnl: null}
    }};
  data.metadata.calculation_version = '2';
  Object.assign(data.result, {calculation_version: '2', currency: 'USD', reporting_period: {start_ms: '0', end_ms: '1000'},
    fills: [fill], execution_attribution: {decision_to_arrival_pnl: '0', arrival_to_fill_pnl: '0',
      unattributed_execution_pnl: '0', covered_quantity: '1', uncovered_quantity: '0'},
    markouts: Object.fromEntries(Object.entries(fill.markouts).map(([key, m]) => [key, {
      pnl: m.pnl ?? '0', covered_quantity: m.pnl == null ? '0' : '1', missing_quantity: '0', stale_quantity: m.pnl == null ? '1' : '0'
    }]))});
  await send('Page.navigate', { url });
  await until(() => responses.length === 1, 'missing snapshot request');
  responses[0]({status: 200, data});
  await until(() => evaluate(() => document.body.innerText.includes('Post-fill markouts')), 'missing coverage');
  const table = label => evaluate(l => document.querySelector(`table[aria-label="${l}"]`).innerText, label);
  assert.match(await table('Markout coverage'), /USD 0\.07/);
  assert.match(await table('Markout coverage'), /Unavailable/);
  await click('.view-nav a[href="#fills"]');
  await click('#view tbody .row-link');
  const trace = await table('Selected reference quotes and post-fill markouts');
  for (const needle of ['Decision','Arrival','q-after','Synthetic A','00:00:00.205Z','USD 0.07','Stale','1 share']) {
    assert.ok(trace.includes(needle), needle);
  }
  await click('.view-nav a[href="#benchmark"]');
  assert.ok(await evaluate(() => document.body.innerText.includes('Reference prices come from the captured ledger')));
});
