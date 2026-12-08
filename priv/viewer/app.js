"use strict";

const pages = {
  overview: ["P&L overview", "Reconcile the ledger and trace contributions to individual fills."],
  scrips: ["Scrips", "Trace contributions by instrument."],
  strategies: ["Strategies", "Review strategy totals, then inspect the positions and fills behind them."],
  signals: ["Signals", "Inspect the contribution of each signal within its strategy."],
  fills: ["Fills", "Trace execution, fees and signal P&L to individual trades."],
  compare: ["Compare snapshots", "Track changes in P&L, positions and fills across two captures."],
  benchmark: ["Benchmark preview", "Test how a different reference price shifts signal and execution P&L."]
};
const counts = new Intl.NumberFormat("en-US");
const captureDate = new Intl.DateTimeFormat("en-GB", {
  dateStyle: "medium", timeStyle: "short", timeZone: "UTC"
});
const fields = {
  instrument: "Scrip", strategy: "Strategy", signal: "Signal", fill_id: "Fill ID", parent_id: "Parent order",
  opening_quantity: "Opening quantity", closing_quantity: "Closing quantity", quantity: "Signed quantity",
  opening_mark: "Opening mark", closing_mark: "Closing mark", fill_price: "Fill price",
  reference_price: "Reference price", position_pnl: "Opening positions", signal_pnl: "Signal P&L",
  execution_pnl: "Gross execution", fees: "Signed fees", net_execution_pnl: "Net execution",
  explained_pnl: "Explained P&L", recorded_pnl: "Recorded P&L", residual: "Residual",
  fill_count: "Fills", gross_buy_value: "Gross buy value", gross_sell_value: "Gross sell value",
  execution_bps: "Execution bps", decision_ms: "Decision time", arrival_ms: "Arrival time", fill_ms: "Fill time",
  decision_quote: "Decision quote", arrival_quote: "Arrival quote", markouts: "Post-fill markouts",
  decision_to_arrival_pnl: "Decision to arrival", arrival_to_fill_pnl: "Arrival to fill",
  unattributed_execution_pnl: "Unattributed execution"
};
const textFields = ["instrument", "strategy", "signal", "fill_id", "parent_id"];
const countFields = ["opening_quantity", "closing_quantity", "quantity", "fill_count"];
const components = ["position_pnl", "signal_pnl", "execution_pnl", "fees", "net_execution_pnl", "explained_pnl"];
const view = document.querySelector("#view");
const snapshotSelect = document.querySelector("#snapshot");
const snapshotMeta = document.querySelector("#snapshot-meta");
const refresh = document.querySelector("#refresh");
const verify = document.querySelector("#verify");
const replayStatus = document.querySelector("#replay-status");
const replayError = document.querySelector("#replay-error");
const refreshError = document.querySelector("#refresh-error");
const unitLabel = document.querySelector("#currency-unit");
const pageTitle = document.querySelector("#page-title");
const pageDescription = document.querySelector("#page-description");
const metaDescription = document.querySelector('meta[name="description"]');
const breadcrumbs = document.querySelector("#breadcrumbs");
const loadingStatus = document.querySelector("#loading-status");
// Only a random key enters browser history. Snapshot rows stay in this document.
const historyRoutes = new Map();
const state = {
  snapshots: [], snapshotId: "", snapshot: null, listing: false, loading: false, error: "",
  snapshotRequest: 0, snapshotController: null, verifying: false, verified: false,
  replayError: "", refreshError: "", route: { page: activePage() }, previewFill: "", drillContext: {}
};

function activePage() {
  const name = location.hash.slice(1);
  return Object.hasOwn(pages, name) ? name : "overview";
}

function el(tag, className = "", ...children) {
  const element = document.createElement(tag);
  if (className) element.className = className;
  element.append(...children);
  return element;
}

function escapeDirectionControls(value) {
  return String(value).replace(/\p{Bidi_Control}/gu, character =>
    "\\u" + character.codePointAt(0).toString(16).padStart(4, "0"));
}

function identifier(value) {
  return el("bdi", "identifier", escapeDirectionControls(value));
}

function action(label, handler, className = "button") {
  const button = el("button", className, label);
  button.type = "button";
  button.addEventListener("click", handler);
  return button;
}

function labeledInput(label, control) {
  const wrapper = el("div", "field");
  const caption = el("label", "", label);
  caption.htmlFor = control.id;
  wrapper.append(caption, control);
  return wrapper;
}

function signClass(value) {
  return value > 0n ? "positive" : value < 0n ? "negative" : "flat";
}

function sign(value, showPlus) {
  return value < 0n ? "−" : value > 0n && showPlus ? "+" : "";
}

function magnitude(value) {
  return value < 0n ? -value : value;
}

function currencyOf(snapshot) {
  const currency = snapshot?.result.reporting_period ? snapshot.result.currency :
    snapshot?.metadata.currency ?? snapshot?.result.currency;
  return typeof currency === "string" && /^[A-Z]{3}$/.test(currency) ? currency : "";
}

function formatAmount(value, currency, showPlus = false) {
  const integer = BigInt(value);
  const absolute = magnitude(integer);
  if (!currency) return sign(integer, showPlus) + counts.format(absolute) + "¢";
  return sign(integer, showPlus) + currency + " " + counts.format(absolute / 100n) + "." + String(absolute % 100n).padStart(2, "0");
}

function amount(value, currency, showPlus = false, color = showPlus) {
  const integer = BigInt(value);
  return el("span", color ? `amount ${signClass(integer)}` : "amount", formatAmount(integer, currency, showPlus));
}

function basisPoints(value) {
  if (value == null) return el("span", "muted", "Unavailable");
  const [whole, decimal] = value.split(".");
  const hundredths = BigInt(whole + (decimal ?? "00"));
  return el("span", `amount ${signClass(hundredths)}`,
    sign(hundredths, true) + counts.format(magnitude(hundredths) / 100n) + "." + String(magnitude(hundredths) % 100n).padStart(2, "0") + " bps");
}

function fieldValue(field, value, currency, delta = false) {
  if (value == null) return el("span", "muted", "Unavailable");
  if (["decision_ms", "arrival_ms", "fill_ms"].includes(field)) return utcLabel(value);
  if (field === "decision_quote" || field === "arrival_quote") return quoteDescription(value, currency);
  if (field === "markouts") return el("div", "", ...horizons.map(([key, label]) =>
    el("p", "", label + " · ", quoteDescription(value[key], currency), " · ",
      fieldValue("markout_pnl", value[key].pnl, currency))));
  if (textFields.includes(field)) return identifier(value);
  if (field === "execution_bps") return basisPoints(value);
  if (countFields.includes(field)) {
    const integer = BigInt(value);
    return el("span", "amount", sign(integer, delta) + counts.format(magnitude(integer)));
  }
  return amount(value, currency, delta || field.endsWith("_pnl"));
}

function timestamp(value) {
  const date = new Date(value);
  return Number.isNaN(date.getTime()) ? "Capture time unavailable" : captureDate.format(date) + " UTC";
}

function shortId(id) {
  return id.slice(0, 12);
}

function snapshotOption(snapshot) {
  const title = snapshot.error ? "Invalid snapshot" : timestamp(snapshot.created_at);
  const option = el("option", "", `${title} · ${shortId(snapshot.id)}`);
  option.value = snapshot.id;
  option.title = snapshot.id;
  return option;
}

async function request(path, body, signal) {
  const response = await fetch(path, body === undefined ? { signal } : {
    method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body)
  });
  const data = await response.json();
  if (!response.ok) throw new Error(data.error ?? `Request failed (${response.status}).`);
  return data;
}

function snapshotPath(id) {
  return "/api/snapshots/" + encodeURIComponent(id);
}

function updateSnapshotBar() {
  const { snapshot, loading, listing, verifying, verified } = state;
  refresh.disabled = listing;
  refresh.title = listing ? "Refreshing snapshots…" : "Refresh snapshots";
  verify.disabled = !snapshot || loading;
  verify.setAttribute("aria-disabled", String(verifying));
  verify.textContent = verifying ? "Verifying…" : "Verify Replay";
  const status = verifying ? "Checking the saved result against the original calculator." :
    verified ? "✓ Replay verified" : "";
  if (replayStatus.textContent !== status) replayStatus.textContent = status;
  replayError.hidden = !state.replayError;
  replayError.textContent = state.replayError;
  refreshError.hidden = !state.refreshError;
  refreshError.textContent = state.refreshError;
  snapshotMeta.hidden = !snapshot;
  if (snapshot) {
    const { calculation_version: version, snapshot_id: id } = snapshot.metadata;
    snapshotMeta.replaceChildren(`Calculator v${version} · `, el("code", "", id));
    if (snapshot.result.reporting_period) snapshotMeta.append(" · ", periodLabel(snapshot.result.reporting_period));
  }
}

async function refreshSnapshots() {
  if (state.listing) return;
  state.listing = true;
  state.refreshError = "";
  if (!state.snapshot && !state.snapshots.length) render();
  else loadingStatus.textContent = "Refreshing the snapshot list.";
  updateSnapshotBar();
  try {
    const { snapshots } = await request("/api/snapshots");
    const inventoryChanged = snapshots.length !== state.snapshots.length ||
      snapshots.some((entry, index) => entry.id !== state.snapshots[index].id ||
        entry.error !== state.snapshots[index].error);
    state.snapshots = snapshots;
    const current = snapshots.find(entry => entry.id === state.snapshotId);
    const preferred = current ?? snapshots.find(entry => !entry.error) ?? snapshots[0];
    snapshotSelect.replaceChildren(...snapshots.map(snapshotOption));
    if (preferred) snapshotSelect.value = preferred.id;
    else snapshotSelect.append(el("option", "", "No saved snapshots"));
    snapshotSelect.disabled = !preferred;
    state.listing = false;
    if (preferred && !preferred.error && preferred.id === state.snapshotId && (state.snapshot || state.loading)) {
      updateSnapshotBar();
      if (state.route.page === "compare" && inventoryChanged) render();
      if (!state.loading) loadingStatus.textContent = "Snapshot list refreshed.";
    } else {
      await selectSnapshot(preferred?.id ?? "");
    }
  } catch (error) {
    state.listing = false;
    const message = "Could not list snapshots. Check the viewer’s snapshot store and refresh. " +
      escapeDirectionControls(error.message);
    if (state.snapshots.length) {
      state.refreshError = message;
      loadingStatus.textContent = "";
    } else {
      snapshotSelect.replaceChildren(el("option", "", "Snapshots unavailable"));
      snapshotSelect.disabled = true;
      state.error = message;
      render();
    }
    updateSnapshotBar();
  }
}

async function selectSnapshot(id, retry = null) {
  const retryFocused = retry && document.activeElement === retry;
  state.snapshotController?.abort();
  const controller = new AbortController();
  const requestId = ++state.snapshotRequest;
  historyRoutes.clear();
  state.route = recordRoute({ page: state.route.page }, true);
  Object.assign(state, {
    snapshotId: id, snapshot: null, error: "", loading: Boolean(id), verifying: false,
    verified: false, replayError: "", snapshotController: id ? controller : null,
    previewFill: "", drillContext: {}
  });
  updateSnapshotBar();
  render();
  if (!id) return;
  const pendingFocus = retryFocused ? view.querySelector(".loading-label") : null;
  if (pendingFocus) {
    pendingFocus.tabIndex = -1;
    pendingFocus.focus({ preventScroll: true });
  }

  try {
    const snapshot = await request(snapshotPath(id), undefined, controller.signal);
    if (requestId === state.snapshotRequest) state.snapshot = snapshot;
  } catch (error) {
    if (requestId !== state.snapshotRequest) return;
    state.error = "Could not open this snapshot. Check its saved files, or recapture from the original ledger. " + escapeDirectionControls(error.message);
  } finally {
    if (requestId === state.snapshotRequest) {
      state.loading = false;
      state.snapshotController = null;
      updateSnapshotBar();
      if (state.route.page === "compare" && state.snapshots.some(entry => !entry.error)) {
        loadingStatus.textContent = state.snapshot ? "Snapshot opened." : state.error;
      } else {
        const restoreFocus = pendingFocus && document.activeElement === pendingFocus;
        render();
        if (state.snapshot) loadingStatus.textContent = "Snapshot opened.";
        if (restoreFocus) focusSection(state.snapshot ? pageTitle : view.querySelector("[data-retry-snapshot]"));
      }
    }
  }
}

async function verifyReplay() {
  if (!state.snapshot || state.verifying) return;
  const requestId = state.snapshotRequest;
  const id = state.snapshotId;
  state.replayError = "";
  state.verified = false;
  state.verifying = true;
  updateSnapshotBar();
  try {
    const result = await request(snapshotPath(id) + "/verify", {});
    if (requestId !== state.snapshotRequest) return;
    if (result.verified !== true || result.id !== id) throw new Error("The viewer did not receive a replay confirmation.");
    state.verified = true;
  } catch (error) {
    if (requestId !== state.snapshotRequest) return;
    state.replayError = "Replay failed. Use the original calculator executable for this snapshot and check the saved files before retrying. " + escapeDirectionControls(error.message);
  } finally {
    if (requestId === state.snapshotRequest) {
      state.verifying = false;
      updateSnapshotBar();
    }
  }
}

function recordRoute(route, replace = false) {
  const key = crypto.randomUUID();
  historyRoutes.set(key, route);
  if (replace) history.replaceState(key, "");
  else history.pushState(key, "", `#${route.page}`);
  return route;
}

function go(page, { row, backLabel, returnFocus, previewFill } = {}) {
  const previous = state.route;
  previous.returnFocus = returnFocus;
  state.route = recordRoute({ page, row, previous, backLabel, previewFill });
  render();
  focusSection();
}

function restoreRoute() {
  const page = activePage();
  const saved = historyRoutes.get(history.state);
  const route = saved?.page === page ? saved : recordRoute({ page }, true);
  if (route === state.route) return;
  const returning = state.route.previous === route;
  state.route = route;
  render();
  focusSection(returning ? view.querySelector("[data-return-focus]") : null);
}

function isPlainClick(event) {
  return event.button === 0 && !event.metaKey && !event.ctrlKey && !event.shiftKey && !event.altKey;
}

function focusSection(target = null) {
  const destination = target ?? pageTitle;
  destination.focus({ preventScroll: true });
  destination.scrollIntoView({ block: "nearest" });
}

function emptyState(title, description, retry = null, isError = false) {
  const panel = el("section", `panel empty-state${isError ? " error-state" : ""}`, el("h2", "", title));
  if (description) panel.append(el("p", "", description));
  if (retry) panel.append(retry);
  if (isError) panel.setAttribute("role", "alert");
  return panel;
}

function loadingLayout(label, summary = false) {
  const section = el("section", "loading-layout", el("p", "loading-label", label));
  if (summary) {
    const metrics = el("div", "skeleton skeleton-summary",
      el("div"), el("div"), el("div"));
    metrics.setAttribute("aria-hidden", "true");
    section.append(metrics);
  }
  const sheet = el("div", "skeleton skeleton-sheet");
  sheet.setAttribute("aria-hidden", "true");
  section.append(sheet);
  return section;
}

function panel(title, description = "") {
  const heading = el("header", "panel-header", el("h2", "", title));
  if (description) heading.append(el("p", "", description));
  return el("section", "panel", heading);
}

function updateHeading() {
  const { page, row, previous, backLabel } = state.route;
  const [title, description] = pages[page];
  const config = drill[page];
  document.title = `${row ? `${config.label} detail` : title} · PnLTrace`;
  metaDescription.content = description;
  pageTitle.replaceChildren(...(row ? [`${config.label} `, identifier(row[config.key])] : [title]));
  pageDescription.hidden = Boolean(row);
  pageDescription.textContent = row ? "" : description;
  breadcrumbs.replaceChildren();
  if (backLabel) {
    const link = el("a", "text-button breadcrumb", decorativeText("‹ "), backLabel);
    link.href = `#${previous.page}`;
    link.addEventListener("click", event => {
      if (!isPlainClick(event)) return;
      event.preventDefault();
      history.back();
    });
    breadcrumbs.append(link);
  }
  breadcrumbs.hidden = breadcrumbs.childElementCount === 0;
}

function render() {
  const { page } = state.route;
  updateHeading();
  unitLabel.hidden = !state.snapshot || page === "compare";
  const currency = currencyOf(state.snapshot);
  unitLabel.textContent = currency ? `Amounts in ${currency}` : "Amounts in cents";
  document.querySelectorAll(".view-nav a").forEach(link => {
    if (link.hash === `#${page}`) link.setAttribute("aria-current", "page");
    else link.removeAttribute("aria-current");
  });
  const pending = state.loading || (state.listing && !state.snapshot);
  const showComparison = page === "compare" && state.snapshots.some(entry => !entry.error);
  view.setAttribute("aria-busy", String(pending && !showComparison));
  const label = state.loading ? "Opening snapshot…" : "Loading snapshots…";
  loadingStatus.textContent = pending ? label : "";
  if (showComparison) {
    view.replaceChildren(compareView());
  } else if (pending) {
    view.replaceChildren(loadingLayout(label, page === "overview"));
  } else if (!state.snapshot) {
    const retry = state.snapshotId ? action("Retry opening snapshot", event =>
      selectSnapshot(state.snapshotId, event.currentTarget)) : action("Refresh snapshots", refreshSnapshots);
    if (state.snapshotId) retry.dataset.retrySnapshot = "";
    view.replaceChildren(state.error ? emptyState("Snapshot unavailable", state.error, retry, true) :
      emptyState("No saved snapshots", "Capture a ledger with the PnLTrace CLI, then refresh the snapshot list.", retry));
  } else if (page === "overview") {
    view.replaceChildren(overview(state.snapshot));
  } else if (page === "benchmark") {
    view.replaceChildren(benchmarkView(state.snapshot));
  } else {
    view.replaceChildren(drillView(page, state.snapshot));
  }
}

snapshotSelect.addEventListener("change", () => selectSnapshot(snapshotSelect.value));
refresh.addEventListener("click", refreshSnapshots);
verify.addEventListener("click", verifyReplay);
document.querySelector(".skip-link").addEventListener("click", event => {
  event.preventDefault();
  focusSection();
});
window.addEventListener("popstate", restoreRoute);
window.addEventListener("hashchange", restoreRoute);

function overview(snapshot) {
  const summary = snapshot.summary;
  const currency = currencyOf(snapshot);
  const reconciled = BigInt(summary.residual) === 0n;
  const cards = el("div", "metric-grid",
    metric("Recorded P&L", summary.recorded_pnl, currency, "recorded",
      el("p", "metric-note", "From the ledger")),
    metric("Explained P&L", summary.explained_pnl, currency, "",
      el("p", "metric-note", "Sum of attributable components")),
    metric("Residual", summary.residual, currency, reconciled ? "" : "residual-open",
      el("p", reconciled ? "metric-note ok" : "metric-note warning",
        decorativeText(reconciled ? "✓" : "!"), reconciled ? "Fully reconciled" : "Unexplained difference")));

  const trading = panel("Trading activity");
  trading.append(statGrid(summary, currency), el("p", "panel-footnote",
    "Positive execution bps indicates improvement versus the reference prices of eligible fills."));
  const ranked = panel("Scrip contributions");
  const extremes = el("dl", "stat-grid rank-grid");
  const { by_scrip: scrips, best_scrip: best, worst_scrip: worst } = summary;
  if (scrips.length > 1 && best.explained_pnl === worst.explained_pnl) {
    extremes.append(el("div", "", el("dt", "", `All ${counts.format(scrips.length)} scrips tied`),
      el("dd", "", amount(best.explained_pnl, currency, true))));
  } else {
    const ranks = scrips.length === 1 ? [["Only scrip", best]] :
      [["Best explained P&L", best], ["Worst explained P&L", worst]];
    for (const [label, row] of ranks) {
      const definition = el("dd", "");
      if (row) {
        const link = rowAction(row.instrument, () => go("scrips", { row, backLabel: "Overview", returnFocus: row }));
        if (state.route.returnFocus === row) link.dataset.returnFocus = "";
        definition.append(link, amount(row.explained_pnl, currency, true));
      } else definition.append(el("span", "muted", "Unavailable"));
      extremes.append(el("div", "", el("dt", "", label), definition));
    }
  }
  ranked.append(extremes);

  const sheet = el("div", "", cards, waterfall(summary, currency), el("div", "support-grid", trading, ranked));
  if (snapshot.result.reporting_period) sheet.append(executionSummary(snapshot.result, currency));
  if (snapshot.result.orders) sheet.append(orderShortfall(snapshot.result, currency));
  return sheet;
}

function metric(label, value, currency, className, note) {
  return el("section", `metric ${className}`, el("h2", "", label),
    el("div", "metric-value", amount(value, currency, true, false)), note);
}

function decorativeText(label) {
  const span = el("span", "", label);
  span.setAttribute("aria-hidden", "true");
  return span;
}

function rowAction(value, handler) {
  const link = action(identifier(value), handler, "text-button row-link");
  link.append(decorativeText("›"));
  return link;
}

function statGrid(stats, currency) {
  const grid = el("dl", "stat-grid");
  for (const key of ["fill_count", "gross_buy_value", "gross_sell_value", "execution_bps"]) {
    grid.append(el("div", "", el("dt", "", fields[key]), el("dd", "", fieldValue(key, stats[key], currency))));
  }
  return grid;
}

function waterfall(summary, currency) {
  const fees = -BigInt(summary.components.fees);
  const bars = [
    ["Opening positions", BigInt(summary.components.position_pnl)],
    ["Signal P&L", BigInt(summary.components.signal_pnl)],
    ["Gross execution", BigInt(summary.components.execution_pnl)],
    [fees > 0n ? "Fee rebates" : "Fees", fees],
    ["Explained P&L", BigInt(summary.explained_pnl), "total"],
    ["Residual", BigInt(summary.residual)],
    ["Recorded P&L", BigInt(summary.recorded_pnl), "recorded-total"]
  ];
  const section = panel("P&L waterfall", "Explained P&L plus the residual equals recorded P&L.");
  section.classList.add("waterfall-panel");
  const chart = waterfallChart(bars, currency);
  const scroller = el("div", "waterfall-scroller", chart);
  scroller.tabIndex = 0;
  scroller.setAttribute("role", "region");
  scroller.setAttribute("aria-label", "Waterfall chart");
  const ledger = el("dl", "");
  for (const [label, value, total] of bars) {
    const row = total ? "subtotal" : label === "Residual" && value !== 0n ? "ledger-residual" : "";
    ledger.append(el("div", row, el("dt", "", label), el("dd", "", amount(value, currency, true, !total))));
  }
  const breakdown = el("section", "component-ledger", el("h3", "ledger-label", "Reconciliation ledger"), ledger);
  section.append(el("div", "waterfall-content", scroller, breakdown));
  return section;
}

function waterfallChart(bars, currency) {
  let running = 0n;
  let min = 0n;
  let max = 0n;
  const ranges = bars.map(([, value, total]) => {
    const start = total ? 0n : running;
    running = start + value;
    if (running < min) min = running;
    if (running > max) max = running;
    return [start, running];
  });
  const idealStep = (max - min) / 4n || 1n;
  const power = 10n ** BigInt(idealStep.toString().length - 1);
  const step = [power, 2n * power, 5n * power, 10n * power].find(value => value >= idealStep);
  const minimumTick = min / step * step;
  const maximumTick = max / step * step;
  const padding = (max - min) / 18n || 1n;
  const span = max - min + 2n * padding;
  const offset = value => `${Number((max + padding - value) * 10000n / span) / 100}%`;
  const chart = el("div", "chart");
  const guides = el("div", "chart-guides");
  const scale = el("div", "chart-scale");
  const labelWidth = Math.max(formatAmount(minimumTick, currency).length, formatAmount(maximumTick, currency).length);
  scale.style.minWidth = `${labelWidth + 1}ch`;
  chart.append(guides, scale);
  for (let tick = minimumTick; tick <= maximumTick; tick += step) {
    const line = el("span", tick === 0n ? "guide zero" : "guide");
    const label = el("span", "axis-label amount", formatAmount(tick, currency));
    line.style.top = label.style.top = offset(tick);
    guides.append(line);
    scale.append(label);
  }

  bars.forEach(([label, value, total], i) => {
    const [start, end] = ranges[i];
    const high = start > end ? start : end;
    const lane = el("div", "chart-lane");
    const bar = el("span", `chart-bar ${total || signClass(value)}`);
    const barHeight = magnitude(value) * 10000n / span;
    bar.style.top = offset(high);
    bar.style.height = `${Number(barHeight) / 100}%`;
    lane.style.gridColumn = String(i + 2);
    lane.append(bar);
    if (i < bars.length - 1) {
      const connector = el("span", "connector");
      connector.style.top = offset(end);
      lane.append(connector);
    }
    const caption = el("div", "chart-label", label, amount(value, currency, true, !total));
    caption.style.gridColumn = String(i + 2);
    chart.append(lane, caption);
  });

  const figure = el("figure", "waterfall", chart);
  figure.setAttribute("aria-hidden", "true");
  return figure;
}

const drill = {
  scrips: { title: "Scrips", label: "Scrip", key: "instrument", source: "by_scrip" },
  strategies: { title: "Strategies", label: "Strategy", key: "strategy", source: "by_strategy" },
  signals: { title: "Signals", label: "Signal", key: "signal", source: "signals" },
  fills: { title: "Fills", label: "Fill", key: "fill_id", source: "fills" }
};

function drillView(page, snapshot) {
  const config = drill[page];
  const currency = currencyOf(snapshot);
  const { row, returnFocus } = state.route;
  if (row) return drillDetail(page, config, row, snapshot, currency);

  const rows = snapshot.summary[config.source] ?? snapshot.result[config.source];
  const columns = page === "fills" ? ["fill_id", "instrument", "strategy", "signal", "quantity",
    "fill_price", "reference_price", "execution_pnl", "fees", "explained_pnl"] :
    [config.key, ...(page === "signals" ? ["strategy"] : []), ...components];
  const context = state.route.table ??= { ...state.drillContext[page] };
  state.drillContext[page] = context;
  const open = row => go(page, { row, backLabel: `All ${config.title.toLowerCase()}`, returnFocus: row });
  const list = el("section", "panel");
  list.append(rowList(rows, columns, currency, {
    label: config.title, context, searchable: true, returnRow: returnFocus, open,
    empty: `This snapshot has no ${config.title.toLowerCase()}.`
  }));
  return list;
}

const horizons = [["100", "100 ms"], ["1000", "1 s"], ["5000", "5 s"]];
const executionFields = [
  ["decision_to_arrival_pnl", "Decision to arrival"],
  ["arrival_to_fill_pnl", "Arrival to fill"],
  ["unattributed_execution_pnl", "Unattributed execution"]
];

function utcLabel(ms) {
  const time = BigInt(ms);
  // Date's representable range is smaller than the ledger's int64 range.
  return time <= 8640000000000000n ? new Date(Number(time)).toISOString() : time + " ms since Unix epoch";
}

function quoteDescription(observation, currency) {
  const q = observation.quote;
  return q ? el("span", "", observation.status + " · ", identifier(q.quote_id), " / ", identifier(q.source),
    " · " + utcLabel(q.time_ms) + " · ", amount(q.price, currency)) : "Missing";
}

function periodLabel(period) {
  return `Reporting period from ${utcLabel(period.start_ms)} to ${utcLabel(period.end_ms)} (end excluded)`;
}

function splitTable(data, currency) {
  const columns = [{title: "Execution component"}, {title: "Contribution", numeric: true}];
  return dataTable(columns, executionFields.map(([key, label]) =>
    [label, fieldValue(key, data[key], currency)]), "Execution contributions");
}

function executionSummary(result, currency) {
  const split = result.execution_attribution;
  const attribution = panel("Execution costs", "The two measured legs and unattributed execution add up to gross execution. Fees are accounted for separately.");
  attribution.append(splitTable(split, currency), el("p", "panel-footnote",
    `Measured on ${counts.format(BigInt(split.covered_quantity))} shares. ${counts.format(BigInt(split.uncovered_quantity))} shares lack a verified split.`));
  const marks = panel("Post-fill markouts", "Each markout values a fill against a later quote. These diagnostics do not enter explained P&L. Coverage counts shares by absolute quantity.");
  const rows = horizons.map(([key, label]) => {
    const mark = result.markouts[key];
    return [label, BigInt(mark.covered_quantity) === 0n ? "Unavailable" : amount(mark.pnl, currency, true),
      ...["covered_quantity", "missing_quantity", "stale_quantity"].map(k => counts.format(BigInt(mark[k])))];
  });
  const columns = [{title: "Horizon"}, ...["Covered P&L", "Covered shares", "Missing shares", "Stale shares"]
    .map(title => ({title, numeric: true}))];
  marks.append(dataTable(columns, rows, "Markout coverage"));
  return el("div", "", attribution, marks);
}

function orderShortfall(result, currency) {
  const section = panel("Parent order shortfall", "Positive cost means a worse outcome. These costs exclude fees and do not enter booked P&L.");
  const totals = result.implementation_shortfall;
  const cost = value => value == null ? "Unavailable" : amount(value, currency, true, false);
  const shares = value => counts.format(BigInt(value));
  const summary = el("dl", "details-list");
  for (const [label, value] of [
    ["Filled execution cost", totals.filled_cost],
    ["Opportunity cost on covered shares", totals.covered_opportunity_cost],
    ["Total shortfall", totals.total_cost]
  ]) {
    summary.append(el("div", "", el("dt", "", label), el("dd", "", cost(value))));
  }
  section.append(summary, el("p", "panel-footnote",
    "Unfilled shares: " + shares(totals.covered_remaining_shares) + " priced, " +
    shares(totals.missing_remaining_shares) + " missing a quote, " + shares(totals.stale_remaining_shares) + " with a stale quote."));
  const labels = ["Parent / instrument", "Side", "Intended", "Filled", "Unfilled", "Decision price", "Evaluation (UTC)",
    "Horizon quote", "Filled cost", "Opportunity cost", "Total shortfall"];
  const columns = labels.map((title, index) => ({title, numeric: [2, 3, 4, 5, 8, 9, 10].includes(index)}));
  const renderOrder = order => [
    el("span", "", identifier(order.parent_id), " / ", identifier(order.instrument)), order.side,
    shares(order.intended_shares), shares(order.filled_shares), shares(order.remaining_shares),
    amount(order.decision_price, currency), utcLabel(order.horizon_ms),
    order.horizon_quote.status === "not_required" ? "Fully filled" : quoteDescription(order.horizon_quote, currency),
    cost(order.filled_cost), cost(order.opportunity_cost), cost(order.total_cost)
  ];
  const table = el("div", "");
  function showPage(page) {
    table.replaceChildren(pagedTable(result.orders, columns, renderOrder, "Shortfall by parent order", page, showPage));
  }
  if (result.orders.length) showPage(0);
  else table.append(el("p", "table-empty", "No parent orders in this ledger."));
  section.append(table);
  return section;
}

function fillTrace(fill, currency) {
  const split = panel("Execution costs", `Signed quantity ${fill.quantity} at ${utcLabel(fill.fill_ms)}. Each leg multiplies signed shares by the earlier price minus the later price.`);
  split.append(splitTable(fill, currency));
  const evidence = panel("Quote evidence", "Each markout multiplies signed shares by the difference between the selected quote and the fill price.");
  const statuses = {ok: "Available", stale: "Stale", missing: "Missing", mismatch: "Decision price mismatch"};
  const entries = [
    ["Decision", fill.decision_ms, fill.decision_quote],
    ["Arrival", fill.arrival_ms, fill.arrival_quote],
    ...horizons.map(([key, label]) => [label, BigInt(fill.fill_ms) + BigInt(key), fill.markouts[key]])
  ];
  const columns = ["Event", "Target (UTC)", "Quote ID / source", "Quote time (UTC)", "Quote price", "Status", "Markout"]
    .map((title, i) => ({title, numeric: i === 4 || i === 6}));
  evidence.append(dataTable(columns, entries.map(([label, target, observation]) => {
    const {quote, status} = observation;
    const identity = quote ? el("span", "", identifier(quote.quote_id), " / ", identifier(quote.source)) : "No quote";
    const why = status === "ok" ? statuses.ok : statuses[status] + ` · ${counts.format(magnitude(BigInt(fill.quantity)))} shares`;
    return [label, utcLabel(target), identity, quote ? utcLabel(quote.time_ms) : "Unavailable",
      quote ? amount(quote.price, currency) : "Unavailable", why,
      !("pnl" in observation) ? "N/A" : fieldValue("markout_pnl", observation.pnl, currency)];
  }), "Selected reference quotes and post-fill markouts"));
  return el("div", "", split, evidence);
}

function drillDetail(page, config, row, snapshot, currency) {
  const key = row[config.key];
  const content = el("div", "");
  const attribution = panel("P&L components");
  const values = row.components ?? row;
  attribution.append(detailsList(components.map(field => [field, values[field]]), currency));

  if (page === "fills") {
    const preview = action("Preview benchmark", () => go("benchmark", {
      backLabel: "Fill details", returnFocus: "preview", previewFill: key
    }), "button button-primary");
    if (state.route.returnFocus === "preview") preview.dataset.returnFocus = "";
    if (snapshot.result.calculation_version === "1") content.append(el("div", "detail-heading", preview));
    const inputs = ["instrument", "strategy", "signal", "quantity", "fill_price", "reference_price", "fees"];
    if (row.parent_id != null) inputs.unshift("parent_id");
    const trade = panel("Fill details");
    trade.append(detailsList(inputs.map(field => [field, row[field]]), currency));
    trade.append(el("p", "panel-footnote", "A negative fee is a rebate."));
    content.append(el("div", "detail-grid", trade, attribution));
    if (snapshot.result.reporting_period) content.append(fillTrace(row, currency));
    return content;
  }

  if (row.components) {
    const trading = panel("Trading activity");
    trading.append(detailsList(["fill_count", "gross_buy_value", "gross_sell_value", "execution_bps"]
      .map(field => [field, row[field]]), currency));
    content.append(el("div", "detail-grid", attribution, trading));
  } else content.append(attribution);

  const match = detailRow => detailRow[config.key] === key &&
    (page !== "signals" || detailRow.strategy === row.strategy);
  const positions = panel("Positions");
  const positionColumns = ["instrument", "strategy", "signal", "opening_quantity", "closing_quantity",
    "opening_mark", "closing_mark", ...components];
  positions.append(rowList(snapshot.result.positions.filter(match), positionColumns, currency, {
    label: "Positions", context: state.route.positions ??= {}, empty: "No positions in this group."
  }));
  const fills = panel("Fills");
  fills.append(rowList(snapshot.result.fills.filter(match),
    ["fill_id", "instrument", "strategy", "signal", "quantity", "fill_price", "reference_price", "explained_pnl"],
    currency, {
      label: "Fills", context: state.route.fills ??= {}, returnRow: state.route.returnFocus,
      open: fill => go("fills", { row: fill, backLabel: `${config.label} details`, returnFocus: fill }),
      empty: "No fills in this group."
    }));
  content.append(positions, fills);
  return content;
}

function detailsList(entries, currency) {
  return el("dl", "details-list", ...entries.map(([field, value]) => el("div", field === "explained_pnl" ? "subtotal" : "",
    el("dt", "", fields[field]), el("dd", "", fieldValue(field, value, currency)))));
}

function rowList(rows, columns, currency, { label, context = {}, searchable, returnRow, open, empty }) {
  const result = el("div", "");
  const data = el("div", "");
  const keys = columns.filter(field => textFields.includes(field));
  const total = el("p", "table-total");
  let input;
  if (searchable && rows.length) {
    input = el("input", "");
    input.type = "search";
    input.id = "filter-rows";
    input.value = context.query ?? "";
    input.autocomplete = "off";
    total.setAttribute("role", "status");
    result.append(el("div", "table-toolbar", labeledInput(`Filter ${label.toLowerCase()}`, input), total));
    input.addEventListener("input", () => update(0));
  }
  result.append(data);

  function update(page) {
    const query = input?.value.trim().toLowerCase();
    const filtered = query ? rows.filter(row => keys.some(key =>
      escapeDirectionControls(row[key]).toLowerCase().includes(query))) : rows;
    context.page = page;
    if (input) {
      context.query = input.value;
      total.textContent = query ? `${counts.format(filtered.length)} of ${counts.format(rows.length)} rows` :
        `${counts.format(rows.length)} ${rows.length === 1 ? "row" : "rows"}`;
    }
    if (!filtered.length) {
      const message = el("div", "table-empty", query ? "No rows match the filter." : empty);
      if (query) message.append(action("Clear filter", () => {
        input.value = "";
        update(0);
        input.focus();
      }, "text-button"));
      data.replaceChildren(message);
      return;
    }
    const display = columns.map(field => ({ title: fields[field], numeric: !textFields.includes(field) }));
    data.replaceChildren(pagedTable(filtered, display, row => columns.map((field, index) => {
      if (index === 0 && open) {
        const link = rowAction(row[field], () => open(row));
        if (row === returnRow) link.dataset.returnFocus = "";
        return link;
      }
      const value = row[field] ?? row.components?.[field];
      return fieldValue(field, value, currency);
    }), label, page, update));
  }
  update(context.page ?? 0);
  return result;
}

function dataTable(columns, renderedRows, label, className = "") {
  const table = el("table", `data-table ${className}`);
  table.setAttribute("aria-label", label);
  const header = el("tr", "", ...columns.map(({ title, numeric }) => {
    const th = el("th", numeric ? "numeric" : "", title);
    th.scope = "col";
    return th;
  }));
  const body = el("tbody", "", ...renderedRows.map(row => el("tr", row.emphasis ? "row-emphasis" : "",
    ...row.map((cell, index) => {
      const numeric = columns[index].numeric;
      if (index !== 0) return el("td", numeric ? "numeric" : "", cell);
      const th = el("th", "row-id", cell);
      th.scope = "row";
      return th;
    }))));
  table.append(el("thead", "", header), body);
  const wrapper = el("div", "table-scroll", table);
  wrapper.tabIndex = 0;
  wrapper.setAttribute("role", "region");
  wrapper.setAttribute("aria-label", label);
  if (columns.length > 6) {
    const hint = el("p", "table-hint", "Scroll to see more columns.");
    hint.setAttribute("aria-hidden", "true");
    return el("div", "", hint, wrapper);
  }
  return wrapper;
}

function pagedTable(rows, columns, renderRow, label, page, update) {
  const pageSize = 25;
  const first = page * pageSize;
  const last = Math.min(first + pageSize, rows.length);
  const table = dataTable(columns, rows.slice(first, last).map(renderRow), label);
  const container = el("div", "", table);
  if (rows.length <= pageSize) return container;

  function changePage(offset) {
    update(page + offset);
    const newPagination = parent.querySelector(".pagination");
    (newPagination.querySelector(offset > 0 ? ".next:not(:disabled)" : ".previous:not(:disabled)") ??
      newPagination.querySelector("button:not(:disabled)")).focus();
  }
  // The mount point persists across page transitions.
  let parent;
  const previous = action("Previous", event => {
    parent = event.currentTarget.closest(".pagination").parentElement.parentElement;
    changePage(-1);
  }, "button previous");
  const next = action("Next", event => {
    parent = event.currentTarget.closest(".pagination").parentElement.parentElement;
    changePage(1);
  }, "button next");
  previous.disabled = first === 0;
  next.disabled = last === rows.length;
  const indicator = el("span", "table-total", `${counts.format(first + 1)}–${counts.format(last)} of ${counts.format(rows.length)}`);
  indicator.setAttribute("aria-live", "polite");
  container.append(el("div", "pagination", previous, indicator, next));
  return container;
}

function compareView() {
  const entries = state.snapshots.filter(entry => !entry.error);
  if (entries.length < 2) return emptyState("Two valid snapshots are required",
    "Capture another ledger for the same reporting period, then refresh the snapshot list.",
    action("Refresh snapshots", refreshSnapshots));

  const rightSnapshot = entries.find(entry => entry.id === state.snapshotId) ?? entries[0];
  const leftSnapshot = entries.find(entry => entry.id !== rightSnapshot.id);
  const left = el("select", "", ...entries.map(snapshotOption));
  const right = el("select", "", ...entries.map(snapshotOption));
  left.id = "baseline-snapshot";
  right.id = "comparison-snapshot";
  left.value = leftSnapshot.id;
  right.value = rightSnapshot.id;
  const confirm = el("input", "");
  confirm.type = "checkbox";
  const checkLabel = el("label", "form-check", confirm, "I confirm both snapshots cover the same reporting period.");
  const submit = el("button", "button button-primary", "Compare snapshots");
  const help = el("p", "form-help");
  help.id = "compare-help";
  confirm.setAttribute("aria-describedby", help.id);
  const form = el("form", "work-form", el("div", "form-inputs",
    labeledInput("Baseline snapshot", left), labeledInput("Comparison snapshot", right)),
    checkLabel, help, el("div", "form-footer", submit));
  const output = el("div", "comparison-output");
  let requestId = 0;

  function update() {
    const sameSnapshot = left.value === right.value;
    submit.disabled = !confirm.checked || sameSnapshot;
    submit.removeAttribute("aria-disabled");
    confirm.disabled = sameSnapshot;
    submit.textContent = "Compare snapshots";
    help.classList.toggle("warning", sameSnapshot);
    help.textContent = sameSnapshot ? "Choose two different snapshots." :
      "Confirm the reporting period from the captured ledgers. Version 1 does not record it.";
  }
  function reset() {
    requestId += 1;
    confirm.checked = false;
    output.replaceChildren();
    update();
  }
  left.addEventListener("change", reset);
  right.addEventListener("change", reset);
  confirm.addEventListener("change", () => {
    requestId += 1;
    output.replaceChildren();
    update();
  });
  form.addEventListener("submit", async event => {
    event.preventDefault();
    if (submit.disabled || submit.getAttribute("aria-disabled") === "true") return;
    const current = ++requestId;
    const params = new URLSearchParams({ left: left.value, right: right.value, same_period: "true" });
    submit.setAttribute("aria-disabled", "true");
    submit.textContent = "Comparing…";
    const pending = loadingLayout("Comparing snapshots…");
    pending.setAttribute("role", "status");
    output.replaceChildren(pending);
    try {
      const result = await request("/api/compare?" + params);
      if (current !== requestId || !form.isConnected) return;
      output.replaceChildren(comparisonOutput(result));
      focusResult(output, submit);
    } catch (error) {
      if (current === requestId && form.isConnected) output.replaceChildren(errorNotice(
        "Could not compare these snapshots. Refresh the snapshot list and check that both captures still open. " + error.message));
    } finally {
      if (current === requestId && form.isConnected) update();
    }
  });
  update();
  return el("div", "", el("section", "panel", form), output);
}

function focusResult(output, submit) {
  if (document.activeElement !== submit && document.activeElement !== document.body) return;
  const heading = output.querySelector("h2");
  heading.tabIndex = -1;
  focusSection(heading);
}

function errorNotice(message) {
  const notice = el("p", "notice error", escapeDirectionControls(message));
  notice.setAttribute("role", "alert");
  return notice;
}

function comparisonOutput({ left, right, comparison }) {
  const leftCurrency = currencyOf(left);
  const rightCurrency = currencyOf(right);
  const deltaCurrency = leftCurrency === rightCurrency ? leftCurrency : null;
  const snapshots = el("div", "comparison-labels");
  for (const [label, snapshot] of [["Baseline", left], ["Comparison", right]]) {
    const meta = snapshot.metadata;
    snapshots.append(el("section", "panel comparison-snapshot", el("h3", "", label),
      el("p", "", `${timestamp(meta.created_at)} · Calculator v${meta.calculation_version}`),
      el("code", "", meta.snapshot_id), ...(snapshot.result.reporting_period ? [el("p", "", periodLabel(snapshot.result.reporting_period))] : [])));
  }

  const totals = panel("P&L movement", deltaCurrency === null ?
    "Monetary changes are unavailable. Each column uses the amount unit of its snapshot." :
    "Change equals comparison minus baseline. The explained change plus the residual change equals the recorded change.");
  const movements = comparison.movements;
  const rows = [
    ["Opening positions", movements.components.position_pnl], ["Signal P&L", movements.components.signal_pnl],
    ["Gross execution", movements.components.execution_pnl], ["Fees / rebates", feeMovement(movements.components.fees)],
    ["Explained P&L", movements.explained_pnl, true], ["Residual", movements.residual, true],
    ["Recorded P&L", movements.recorded_pnl, true]
  ];
  totals.append(el("div", "comparison-context", snapshots));
  const notes = comparison.notes.filter(Boolean);
  if (notes.length) {
    const checks = el("details", "notice comparison-checks", el("summary", "", "Comparison checks"),
      el("ul", "", ...notes.map(note => el("li", "", note))));
    checks.open = true;
    totals.querySelector(".comparison-context").append(checks);
  }
  totals.append(movementTable(rows, ["Baseline", "Comparison", "Change"], leftCurrency, rightCurrency, deltaCurrency));
  return el("div", "", totals,
    changePanel("Position changes", comparison.positions, false, leftCurrency, rightCurrency, deltaCurrency),
    changePanel("Fill changes", comparison.fills, true, leftCurrency, rightCurrency, deltaCurrency));
}

function feeMovement(fees) {
  return { left: -BigInt(fees.left), right: -BigInt(fees.right), delta: -BigInt(fees.delta) };
}

function monetaryDelta(value, currency) {
  return currency === null ? el("span", "muted", "Unavailable") : amount(value, currency, true);
}

function movementTable(entries, titles, leftCurrency, rightCurrency, deltaCurrency = leftCurrency) {
  const units = [leftCurrency || "¢", rightCurrency || "¢", deltaCurrency === null ? "" : deltaCurrency || "¢"];
  const columns = [{ title: "Component" }, ...titles.map((title, index) => ({
    title: units[index] ? `${title} (${units[index]})` : title, numeric: true
  }))];
  const rows = entries.map(([label, movement, emphasis]) => {
    const row = [label, amount(movement.left, leftCurrency), amount(movement.right, rightCurrency),
      monetaryDelta(movement.delta, deltaCurrency)];
    row.emphasis = emphasis;
    return row;
  });
  return dataTable(columns, rows, "P&L movement", "compare-table");
}

function changePanel(title, groups, fills, leftCurrency, rightCurrency, deltaCurrency) {
  const changes = panel(title);
  const keys = fills ? ["fill_id", "instrument", "strategy", "signal"] : ["instrument", "strategy", "signal"];
  for (const [key, label] of [["added", "Added"], ["removed", "Removed"], ["changed", "Changed"]]) {
    const rows = groups[key];
    const details = el("details", "change-list", el("summary", "", `${label} (${counts.format(rows.length)})`));
    details.open = rows.length > 0;
    if (!rows.length) {
      details.append(el("p", "table-empty", `No ${key} ${fills ? "fills" : "positions"}.`));
    } else if (key === "changed") {
      const columns = [...keys.map(field => ({ title: fields[field] })), { title: "Fields changed" },
        { title: "Explained P&L change", numeric: true }];
      const mount = el("div", "");
      const renderRow = row => {
        const summary = el("dl", "change-fields");
        for (const field of Object.keys(fields)) {
          if (!(field in row.changes)) continue;
          const diff = row.changes[field];
          summary.append(el("div", "", el("dt", "", fields[field]), el("dd", "",
            el("span", "change-value", fieldValue(field, diff.left, leftCurrency)), " → ",
            el("span", "change-value", fieldValue(field, diff.right, rightCurrency)))));
        }
        const delta = row.changes.explained_pnl?.delta ?? "0";
        return [...keys.map(field => identifier(row.right[field])), summary,
          monetaryDelta(delta, deltaCurrency)];
      };
      const update = page => mount.replaceChildren(pagedTable(rows, columns, renderRow, `Changed ${title.toLowerCase().split(" ")[0]} rows`, page, update));
      update(0);
      details.append(mount);
    } else {
      const currency = key === "added" ? rightCurrency : leftCurrency;
      const detailsKeys = fills ? ["quantity", "fill_price", "reference_price", "fees", "explained_pnl"] :
        ["opening_quantity", "closing_quantity", "opening_mark", "closing_mark", "explained_pnl"];
      details.append(rowList(rows, [...keys, ...detailsKeys], currency, { label: `${label} ${fills ? "fills" : "positions"}` }));
    }
    changes.append(details);
  }
  return changes;
}

function benchmarkView(snapshot) {
  if (snapshot.result.reporting_period) return emptyState("Reference prices come from the captured ledger",
    "Open a fill to inspect its timestamped quotes. To compare a different reference, capture a separate ledger with the revised quote.");
  const currency = currencyOf(snapshot);
  const route = state.route;
  if (!snapshot.result.fills.length) return emptyState("No fills to preview",
    "Choose a snapshot with at least one fill.");

  const byId = new Map(snapshot.result.fills.map(row => [row.fill_id, row]));
  const fill = el("select", "");
  fill.id = "benchmark-fill";
  for (const row of snapshot.result.fills) {
    const option = el("option", "", `\u2068${escapeDirectionControls(row.fill_id)}\u2069 · \u2068${escapeDirectionControls(row.instrument)}\u2069`);
    option.value = row.fill_id;
    fill.append(option);
  }
  const preferredFill = route.previewFill ?? state.previewFill;
  if (byId.has(preferredFill)) fill.value = preferredFill;
  const reference = el("input", "");
  reference.id = "benchmark-price";
  reference.type = "text";
  reference.inputMode = "numeric";
  reference.required = true;
  reference.pattern = "[0-9]+";
  reference.setAttribute("aria-describedby", "benchmark-saved");
  const help = el("p", "form-help");
  help.id = "benchmark-saved";
  const submit = el("button", "button button-primary", "Run preview");
  const priceField = labeledInput("Alternative reference price in cents", reference);
  priceField.append(help);
  const form = el("form", "work-form", el("div", "form-inputs", labeledInput("Fill", fill),
    priceField), el("div", "form-footer", submit, el("p", "form-help", "Preview values are temporary.")));
  const output = el("div", "preview-output");
  let requestId = 0;

  function reset() {
    requestId += 1;
    output.replaceChildren();
    submit.removeAttribute("aria-disabled");
    submit.textContent = "Run preview";
    reference.removeAttribute("aria-invalid");
  }
  function updatePrice() {
    reset();
    route.previewFill = state.previewFill = fill.value;
    const original = byId.get(fill.value).reference_price;
    reference.value = original;
    help.textContent = `Saved reference price ${formatAmount(original, currency)}. Enter whole, nonnegative cents.`;
  }
  fill.addEventListener("change", updatePrice);
  reference.addEventListener("input", reset);
  form.addEventListener("submit", async event => {
    event.preventDefault();
    if (submit.getAttribute("aria-disabled") === "true") return;
    const current = ++requestId;
    const original = byId.get(fill.value).reference_price;
    const digits = reference.value.replace(/^0+(?=[0-9])/u, "");
    if (digits.length > 19 || BigInt(digits) > 9223372036854775807n) {
      output.replaceChildren(errorNotice("Enter an alternative reference price between 0 and 9,223,372,036,854,775,807 cents."));
      reference.setAttribute("aria-invalid", "true");
      reference.focus();
      return;
    }
    const newPrice = BigInt(digits);
    submit.setAttribute("aria-disabled", "true");
    submit.textContent = "Running preview…";
    const pending = loadingLayout("Running benchmark preview…");
    pending.setAttribute("role", "status");
    output.replaceChildren(pending);
    try {
      const result = await request(snapshotPath(state.snapshotId) + "/preview", {
        fill_id: fill.value, reference_price: String(newPrice)
      });
      if (current !== requestId || !form.isConnected) return;
      const movements = result.comparison.movements;
      const preview = panel("Benchmark preview results", "The original calculator reran the ledger with the alternative reference price.");
      const rows = [
        ["Reference price", { left: original, right: result.reference_price, delta: newPrice - BigInt(original) }],
        ["Signal P&L", movements.components.signal_pnl], ["Gross execution", movements.components.execution_pnl],
        ["Explained P&L", movements.explained_pnl, true], ["Residual", movements.residual, true],
        ["Recorded P&L", movements.recorded_pnl, true]
      ];
      preview.append(movementTable(rows, ["Saved", "Preview", "Preview minus saved"], currency, currency));
      output.replaceChildren(el("p", "notice success", "Explained P&L and the residual stayed the same."), preview);
      focusResult(output, submit);
    } catch (error) {
      if (current === requestId && form.isConnected) output.replaceChildren(errorNotice(
        "Benchmark preview failed. Check the reference price and use the original calculator executable. " + error.message));
    } finally {
      if (current === requestId && form.isConnected) {
        submit.removeAttribute("aria-disabled");
        submit.textContent = "Run preview";
      }
    }
  });
  updatePrice();
  return el("div", "", el("section", "panel", form), output);
}

document.querySelector(".rail").addEventListener("click", event => {
  const link = event.target.closest(".view-nav a, .wordmark");
  if (!link || !isPlainClick(event)) return;
  event.preventDefault();
  const page = link.hash.slice(1);
  if (page !== state.route.page || state.route.row || state.route.backLabel) go(page);
});

recordRoute(state.route, true);
refreshSnapshots();
