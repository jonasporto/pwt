#!/usr/bin/env node
// pwt router: a stable public port per worktree, owned by this process.
//
// While a worktree's server runs, its public port forwards to it (HTTP and
// WebSocket upgrades, X-Forwarded-* set). While it is stopped, the public
// port stays open: the first request runs `pwt server <wt> --bg`, a browser
// gets a page that shows the boot steps live, and other clients are held
// until the server listens. Servers nobody reached for idle_minutes are
// stopped with `pwt servers stop --idle`, which refuses while they are busy.
//
// Naming, policy and job control live in bash (lib/pwt/router.sh): this file
// asks `pwt router routes --porcelain` what exists and calls pwt to act, so
// the router and the CLI can never disagree about which server is which.
// No dependencies: node's http/net only.

"use strict";

const http = require("http");
const net = require("net");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");

const PWT_DIR = process.env.PWT_DIR || path.join(os.homedir(), ".pwt");
const PWT_BIN = process.env.PWT_BIN || "pwt";
const ROUTER_DIR = path.join(PWT_DIR, "router");
const CONFIG_FILE = path.join(PWT_DIR, "config");
const ACTIVITY_FILE = path.join(ROUTER_DIR, "activity");
// `pwt router touch` writes an epoch here: router/touch/<project>/<worktree>
const TOUCH_DIR = path.join(ROUTER_DIR, "touch");
// Pseudo-project of the names other tools register (pwt router register)
const REGISTRY = "@registry";
const REFRESH_MS = Number(process.env.PWT_ROUTER_REFRESH_MS || 30000);
const IDLE_TICK_MS = Number(process.env.PWT_ROUTER_IDLE_TICK_MS || 15000);

const DEFAULTS = {
  port: "7600",
  listen: "127.0.0.1,::1",
  host_routing: "false",
  hold_seconds: "30",
  boot_timeout: "120",
  idle_minutes: "30",
  expose_logs: "true",
  wake_on: "any",
  remote: "false",
  trusted_proxies: "",
};

function log(msg) {
  console.log(`${new Date().toISOString()} ${msg}`);
}

// ---------------------------------------------------------------- config

function unescapeValue(v) {
  return v.replace(/\\(n|t|r|\\)/g, (_, c) => ({ n: "\n", t: "\t", r: "\r", "\\": "\\" })[c]);
}

function readKV(file) {
  const out = {};
  try {
    for (const line of fs.readFileSync(file, "utf8").split("\n")) {
      const i = line.indexOf("=");
      if (i > 0 && !(line.slice(0, i) in out)) out[line.slice(0, i)] = unescapeValue(line.slice(i + 1));
    }
  } catch (_) {}
  return out;
}

let configCache = null;
let configAt = 0;
function config(key) {
  if (!configCache || Date.now() - configAt > 2000) {
    const kv = readKV(CONFIG_FILE);
    configCache = { ...DEFAULTS };
    for (const k of Object.keys(kv)) if (k.startsWith("router.") && kv[k] !== "") configCache[k.slice(7)] = kv[k];
    configAt = Date.now();
  }
  return configCache[key];
}

function configNumber(key) {
  const n = Number(config(key));
  return Number.isFinite(n) && n >= 0 ? n : Number(DEFAULTS[key]);
}

// --------------------------------------------------------------- routes

// key "project\tworktree" -> { key, project, worktree, port, publicPort }
let instances = new Map();
// host -> instance key, and wildcard suffixes ".<host>" -> key
let hosts = new Map();
let wildcards = [];
let ambiguous = new Map(); // alias host -> [instance keys] claiming it
let refreshing = null;
let lastRefresh = 0;

function childEnv() {
  const env = { ...process.env, PWT_NO_UPDATE_CHECK: "1", PWT_AGENT: "1" };
  // The router may have been started from inside a worktree's shell; its
  // context must not leak into the commands it runs for other worktrees.
  for (const k of ["PWT_PORT", "PWT_WORKTREE", "PWT_WORKTREE_PATH", "PWT_BRANCH", "PWT_TICKET",
    "PWT_PROJECT", "PWT_ARGS", "PWT_BOOT_FILE", "PWT_BG", "PWT_NO_INPUT", "PWT_ROUTER_PORT",
    "PWT_ROUTER_LISTEN", "PWT_PUBLIC_PORT", "PWT_PUBLIC_URL", "PWT_HOST", "PWT_URL", "PWT_HOSTS"]) {
    delete env[k];
  }
  return env;
}

function runPwt(args, timeoutMs) {
  return new Promise((resolve) => {
    let out = "";
    let child;
    try {
      child = spawn(PWT_BIN, args, { cwd: os.homedir(), env: childEnv(), stdio: ["ignore", "pipe", "pipe"] });
    } catch (e) {
      resolve({ code: -1, out: String(e) });
      return;
    }
    const keep = (d) => {
      out += d;
      if (out.length > 16384) out = out.slice(-16384);
    };
    child.stdout.on("data", keep);
    child.stderr.on("data", keep);
    let timer = null;
    if (timeoutMs) timer = setTimeout(() => child.kill("SIGTERM"), timeoutMs);
    child.on("error", (e) => {
      if (timer) clearTimeout(timer);
      resolve({ code: -1, out: out + String(e) });
    });
    child.on("close", (code) => {
      if (timer) clearTimeout(timer);
      resolve({ code: code === null ? -1 : code, out });
    });
  });
}

function refreshRoutes() {
  if (refreshing) return refreshing;
  refreshing = runPwt(["router", "routes", "--porcelain"], 60000).then(({ code, out }) => {
    refreshing = null;
    lastRefresh = Date.now();
    if (code !== 0) {
      log(`routes refresh failed (exit ${code}): ${out.trim().split("\n").pop() || ""}`);
      return;
    }
    const next = new Map();
    const nextHosts = new Map();
    const nextWild = [];
    // Worktree aliases ("=<name>") come after every own host: an alias never
    // takes a host a worktree owns, and one claimed by two worktrees routes
    // to neither (the request gets the choices)
    const aliasClaims = new Map();
    for (const line of out.split("\n")) {
      const [host, project, worktree, port, alias, , publicPort, idleSeconds] = line.split("\t");
      // A registered name may live on a unix socket: "unix:<path>"
      const socket = port && port.startsWith("unix:/") ? port.slice(5) : null;
      if (!host || !project || !worktree || !(Number(port) || socket)) continue;
      const key = `${project}\t${worktree}`;
      if (!alias) {
        // idleSeconds: the instance's own window (pwt computes it: fixed, or
        // adaptive to its boot time); absent from an older pwt, use idle_minutes
        const idle = idleSeconds === undefined || idleSeconds === "" ? null : Number(idleSeconds);
        next.set(key, { key, project, worktree, port: socket ? 0 : Number(port), socket, publicPort: Number(publicPort) || 0, idleSeconds: idle });
      }
      if (alias === "*") nextWild.push({ suffix: host.slice(1), key });
      else if (alias && alias.startsWith("=")) {
        if (!aliasClaims.has(host)) aliasClaims.set(host, new Set());
        aliasClaims.get(host).add(key);
      } else if (!nextHosts.has(host)) nextHosts.set(host, key);
    }
    const nextAmbiguous = new Map();
    for (const [host, keys] of aliasClaims) {
      if (nextHosts.has(host)) continue;
      if (keys.size === 1) nextHosts.set(host, [...keys][0]);
      else nextAmbiguous.set(host, [...keys].sort());
    }
    // Longest suffix first: *.wt.proj.localhost wins over *.proj.localhost
    nextWild.sort((a, b) => b.suffix.length - a.suffix.length);
    instances = next;
    hosts = nextHosts;
    ambiguous = nextAmbiguous;
    wildcards = nextWild;
    return syncListeners();
  });
  return refreshing;
}

function bareHost(hostHeader) {
  let host = String(hostHeader).toLowerCase();
  if (host.startsWith("[")) host = host.slice(0, host.indexOf("]") + 1);
  else host = host.replace(/:\d+$/, "");
  return host.replace(/\.$/, "");
}

function instanceForHost(hostHeader) {
  if (!hostHeader) return null;
  const host = bareHost(hostHeader);
  let key = hosts.get(host);
  if (!key) {
    const w = wildcards.find((c) => host.endsWith(c.suffix) && host.length > c.suffix.length);
    if (w) key = w.key;
  }
  return key ? instances.get(key) || null : null;
}

// ------------------------------------------------------------- activity

// key -> { last (ms), inFlight, routed }
const activity = new Map();
let activityDirty = false;

function act(inst) {
  let a = activity.get(inst.key);
  if (!a) {
    a = { last: Date.now(), inFlight: 0, routed: false };
    activity.set(inst.key, a);
  }
  return a;
}

function begin(inst) {
  const a = act(inst);
  a.inFlight++;
  a.last = Date.now();
  a.routed = true;
  activityDirty = true;
  let done = false;
  return () => {
    if (done) return;
    done = true;
    a.inFlight = Math.max(0, a.inFlight - 1);
    a.last = Date.now();
    activityDirty = true;
  };
}

// wake_on navigate: only a page the person opens wakes a server and keeps
// it awake. A tab left open keeps reconnecting its websocket and polling;
// that alone must not hold a dev set in memory for hours. Fetch Metadata
// says what a request is; a client without it (curl, an old browser)
// counts as a navigation when it is a GET that accepts HTML.
function isNavigation(req) {
  const mode = req.headers["sec-fetch-mode"];
  if (mode) return mode === "navigate";
  return !req.headers.upgrade && wantsHtml(req);
}

function counts(req) {
  return config("wake_on") !== "navigate" || isNavigation(req);
}

function asleepCommand(inst) {
  return `pwt router: ${inst.project}/${inst.worktree} is asleep (wake_on navigate: open it in a browser)\nwake it: ${wakeCommand(inst)}`;
}

// A touch counts as a request (the idle clock starts or restarts); each
// touch is taken once, so a stopped server is not probed again for it
function applyTouch(inst) {
  let t;
  try {
    t = Number(fs.readFileSync(path.join(TOUCH_DIR, inst.project, inst.worktree), "utf8").trim()) * 1000;
  } catch (_) {
    return;
  }
  if (!(t > 0)) return;
  const a = act(inst);
  if (a.touchSeen === t) return;
  a.touchSeen = t;
  if (t > a.last || !a.routed) {
    a.last = Math.max(a.last, t);
    a.routed = true;
    activityDirty = true;
  }
}

function writeActivity() {
  if (!activityDirty) return;
  activityDirty = false;
  const lines = [];
  for (const [key, a] of activity) lines.push(`${key}\t${Math.floor(a.last / 1000)}\t${a.inFlight}`);
  const tmp = `${ACTIVITY_FILE}.tmp.${process.pid}`;
  try {
    fs.mkdirSync(ROUTER_DIR, { recursive: true });
    fs.writeFileSync(tmp, lines.join("\n") + (lines.length ? "\n" : ""));
    fs.renameSync(tmp, ACTIVITY_FILE);
  } catch (e) {
    log(`activity write failed: ${e.message}`);
  }
}

// --------------------------------------------------------------- probes

// Which loopback address a server answers on (127.0.0.1 or ::1), or null
function probeOne(host, port) {
  return new Promise((resolve) => {
    const s = net.connect({ host, port });
    const finish = (ok) => {
      s.destroy();
      resolve(ok);
    };
    s.setTimeout(1000, () => finish(false));
    s.once("connect", () => finish(true));
    s.once("error", () => finish(false));
  });
}

async function probe(port) {
  if (await probeOne("127.0.0.1", port)) return "127.0.0.1";
  if (await probeOne("::1", port)) return "::1";
  return null;
}

// Where an instance answers: "unix" for its socket, a loopback address
// for its port, or null
function probeInst(inst) {
  if (!inst.socket) return probe(inst.port);
  return new Promise((resolve) => {
    const s = net.connect({ path: inst.socket });
    const finish = (ok) => {
      s.destroy();
      resolve(ok ? "unix" : null);
    };
    s.setTimeout(1000, () => finish(false));
    s.once("connect", () => finish(true));
    s.once("error", () => finish(false));
  });
}

// ----------------------------------------------------------------- boot

function bootFile(inst, prev) {
  return path.join(PWT_DIR, "state", inst.project, `${inst.worktree}.boot${prev ? ".prev" : ""}.jsonl`);
}

function readJsonl(file) {
  try {
    return fs
      .readFileSync(file, "utf8")
      .split("\n")
      .filter(Boolean)
      .map((l) => {
        try {
          return JSON.parse(l);
        } catch (_) {
          return null;
        }
      })
      .filter(Boolean);
  } catch (_) {
    return [];
  }
}

function tail(file, lines) {
  try {
    const st = fs.statSync(file);
    const len = Math.min(st.size, 16384);
    const fd = fs.openSync(file, "r");
    const buf = Buffer.alloc(len);
    fs.readSync(fd, buf, 0, len, st.size - len);
    fs.closeSync(fd);
    return buf.toString("utf8").split("\n").slice(-lines).join("\n");
  } catch (_) {
    return "";
  }
}

// key -> { state: booting|failed, startedAt, error, output, ready: Promise<addr|null> }
const boots = new Map();

function wake(inst) {
  const existing = boots.get(inst.key);
  if (existing && existing.state === "booting") return existing;
  // A failure stays visible for a few seconds before a reload retries
  if (existing && existing.state === "failed" && Date.now() - existing.failedAt < 5000) return existing;

  const b = { state: "booting", startedAt: Date.now(), error: "", output: "" };
  boots.set(inst.key, b);
  const timeoutMs = configNumber("boot_timeout") * 1000;
  const fail = (msg) => {
    if (b.state !== "booting") return;
    b.state = "failed";
    b.error = msg;
    b.failedAt = Date.now();
    log(`wake ${inst.project}/${inst.worktree}: failed: ${msg}`);
  };
  log(`wake ${inst.project}/${inst.worktree}: starting server (port ${inst.port})`);
  // A name another tool registered runs its own --start command
  const startArgs = inst.project === REGISTRY
    ? ["router", "wake", inst.worktree]
    : ["--project", inst.project, "server", inst.worktree, "--bg", "--no-input"];
  runPwt(startArgs, timeoutMs).then(({ code, out }) => {
    b.output = out;
    // 4 = already running: another wake (or a human) got there first
    if (code !== 0 && !(code === 4 && /Already running/.test(out))) {
      fail(lastMeaningfulLine(out) || `pwt server exited with ${code}`);
    }
  });
  b.ready = new Promise((resolve) => {
    const tick = async () => {
      const addr = await probeInst(inst);
      // A failure this boot recorded wins over an open port (READY_PATH
      // refused: the port is open, the app answers 403)
      const lines = readJsonl(bootFile(inst));
      const bootFail = lines.find((l) => l.step === "boot" && l.state === "fail" && l.ts_ms >= b.startedAt - 2000);
      if (bootFail) fail(bootFail.detail || "boot failed");
      if (addr && b.state === "booting" && !awaitingReady(inst, b.startedAt)) {
        boots.delete(inst.key);
        log(`wake ${inst.project}/${inst.worktree}: ready after ${Date.now() - b.startedAt}ms`);
        resolve(addr);
        return;
      }
      if (b.state === "failed") return resolve(null);
      if (Date.now() - b.startedAt > timeoutMs) {
        fail(`not listening on ${inst.socket || `port ${inst.port}`} after ${configNumber("boot_timeout")}s`);
        return resolve(null);
      }
      setTimeout(tick, 300);
    };
    tick();
  });
  return b;
}

// A boot with READY_PATH (its "listen start" says ready=<path>) is ready
// when pwt's watcher records "listen done": the page answered with the
// worktree's host. Until then an open port is not enough (a framework
// that refuses the host answers 403 to every page).
function awaitingReady(inst, startedAt) {
  const lines = readJsonl(bootFile(inst));
  let i = -1;
  lines.forEach((l, k) => {
    if (l.step === "boot" && l.state === "start") i = k;
  });
  if (i < 0 || (lines[i].ts_ms || 0) < startedAt - 2000) return false;
  let waiting = false;
  for (const l of lines.slice(i)) {
    if (l.step !== "listen") continue;
    if (l.state === "start") waiting = /(^| )ready=/.test(l.detail || "");
    else waiting = false;
  }
  return waiting;
}

function lastMeaningfulLine(out) {
  const lines = out
    .replace(/\x1b\[[0-9;]*m/g, "")
    .split("\n")
    .map((l) => l.trim())
    .filter(Boolean);
  const err = lines.find((l) => /^Error|cap reached|failed/i.test(l));
  return err || lines.pop() || "";
}

function bootStatus(inst, listening) {
  const b = boots.get(inst.key);
  // Until `pwt server` rotates the file, it still holds the previous boot:
  // the current boot is the one whose "boot start" came after this wake
  const current = readJsonl(bootFile(inst));
  let startIdx = -1;
  current.forEach((l, i) => {
    if (l.step === "boot" && l.state === "start") startIdx = i;
  });
  const fresh = !b || (startIdx >= 0 && (current[startIdx].ts_ms || 0) >= b.startedAt - 1000);
  const lines = fresh ? current.slice(Math.max(startIdx, 0)) : [];
  // ...and that unrotated boot, if it finished, is the best estimate yet
  const unrotated = !fresh && current.some((l) => l.step === "boot" && l.state === "done");
  const prev = unrotated ? current : readJsonl(bootFile(inst, true));
  const prevDur = {};
  for (const l of prev) if (l.state === "done" && Number.isFinite(l.duration_ms)) prevDur[l.step] = l.duration_ms;
  const order = [];
  const steps = {};
  let bootStart = null;
  let logPath = "";
  for (const l of lines) {
    if (l.step === "boot") {
      if (l.state === "start") bootStart = l.ts_ms;
      continue;
    }
    if (!steps[l.step]) {
      steps[l.step] = { step: l.step, state: l.state, duration_ms: null, eta_ms: prevDur[l.step] ?? null, detail: "" };
      order.push(l.step);
    }
    const s = steps[l.step];
    s.state = l.state;
    if (l.state === "start") s.started_ms = l.ts_ms;
    if (Number.isFinite(l.duration_ms)) s.duration_ms = l.duration_ms;
    if (l.detail) s.detail = l.detail;
    const m = /log=(\S+)/.exec(l.detail || "");
    if (m) logPath = m[1];
  }
  const now = Date.now();
  for (const name of order) {
    const s = steps[name];
    if (s.state === "start" && s.started_ms) s.elapsed_ms = now - s.started_ms;
    delete s.started_ms;
  }
  // Steps the last good boot had and this one has not reached yet
  for (const l of prev) {
    if (l.step === "boot" || steps[l.step] || l.state !== "done") continue;
    steps[l.step] = { step: l.step, state: "pending", duration_ms: null, eta_ms: l.duration_ms, detail: "" };
    order.push(l.step);
  }
  // listen starts with the job but is the wait for the port: show it last
  const li = order.indexOf("listen");
  if (li >= 0) order.push(order.splice(li, 1)[0]);
  if (steps.listen) steps.listen.label = "waiting for port";
  let state = listening ? "ready" : "stopped";
  if (!listening && b) state = b.state;
  const startedAt = b ? b.startedAt : bootStart;
  const out = {
    project: inst.project,
    worktree: inst.worktree,
    state,
    elapsed_ms: startedAt && state === "booting" ? now - startedAt : null,
    eta_ms: prevDur.boot ?? null,
    steps: order.map((n) => steps[n]),
    error: b && b.state === "failed" ? b.error : "",
    log_tail: "",
  };
  // Remote: a log tail or a step's detail (log=<path>) can carry secrets
  // and paths; never to visitors
  if (remoteMode()) for (const s of out.steps) s.detail = "";
  if (state === "failed" && config("expose_logs") !== "false" && !remoteMode()) {
    out.log_tail = logPath ? tail(logPath, 40) : (b && b.output) || "";
  }
  return out;
}

// ---------------------------------------------------------------- pages

function escapeHtml(s) {
  return String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
}

function wantsHtml(req) {
  return req.method === "GET" && /text\/html/.test(req.headers.accept || "");
}

function sendText(res, status, msg, extra) {
  if (res.headersSent) return res.end();
  res.writeHead(status, { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store", ...(extra || {}) });
  res.end(msg + "\n");
}

function sendJson(res, status, obj) {
  res.writeHead(status, { "Content-Type": "application/json", "Cache-Control": "no-store" });
  res.end(JSON.stringify(obj) + "\n");
}

// The page polls /__pwt/boot on its own origin and reloads the original URL
// once the server listens. Without JavaScript the meta refresh retries.
function bootPage(inst, status) {
  const title = `${inst.project} / ${inst.worktree}`;
  return `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<noscript><meta http-equiv="refresh" content="3"></noscript>
<title>Starting ${escapeHtml(title)}</title>
<style>
:root{color-scheme:light dark;--bg:#fafaf9;--fg:#1c1917;--mute:#78716c;--ok:#15803d;--bad:#b91c1c;--line:#e7e5e4}
@media (prefers-color-scheme:dark){:root{--bg:#1c1917;--fg:#f5f5f4;--mute:#a8a29e;--ok:#4ade80;--bad:#f87171;--line:#44403c}}
body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.5 system-ui,sans-serif}
main{max-width:560px;margin:12vh auto;padding:0 16px}
h1{font-size:18px;font-weight:600;margin:0 0 4px}
p{margin:0 0 20px;color:var(--mute)}
ol{list-style:none;padding:0;margin:0;border-top:1px solid var(--line)}
li{display:flex;gap:12px;padding:8px 0;border-bottom:1px solid var(--line);font-variant-numeric:tabular-nums}
li .n{flex:1}li .t{color:var(--mute)}
li.done .s{color:var(--ok)}li.fail .s{color:var(--bad)}li.pending{color:var(--mute)}
.s{width:1.2em;text-align:center}
pre{overflow:auto;font-size:12px;padding:12px;border:1px solid var(--line);border-radius:6px;max-height:40vh}
.err{color:var(--bad)}
</style></head>
<body><main>
<h1 id="h">Starting ${escapeHtml(title)}</h1>
<p id="sub">The server was asleep. This page reloads when it is ready.</p>
<ol id="steps"></ol>
<div id="fail"></div>
</main>
<script>
const initial = ${JSON.stringify(status).replace(/</g, "\\u003c")};
const fmt = (ms) => ms == null ? "" : (ms < 1000 ? ms + " ms" : (ms / 1000).toFixed(1) + " s");
const icon = {done: "\\u2713", fail: "\\u2717", start: "\\u2026", skip: "\\u2013", pending: "\\u00b7"};
// Navigate to the original URL exactly once: every extra reload while the
// first (slow, cold) page is still loading cancels it in the browser but not
// in the server, and a dev server serving several abandoned first loads at
// once can deadlock (seen with a Rails reloader compiling assets)
let navigating = false;
function render(s) {
  if (navigating) return false;
  if (s.state === "ready") {
    navigating = true;
    document.getElementById("h").textContent = "Loading " + s.project + " / " + s.worktree;
    document.getElementById("sub").textContent = "The server is up. Loading the app; the first page can take a while.";
    location.replace(location.href);
    return false;
  }
  const ol = document.getElementById("steps");
  ol.textContent = "";
  for (const st of s.steps) {
    const li = document.createElement("li");
    li.className = st.state;
    const t = st.state === "done" || st.state === "fail" ? fmt(st.duration_ms)
      : st.state === "start" ? fmt(st.elapsed_ms) + (st.eta_ms != null ? " of ~" + fmt(st.eta_ms) : "")
      : st.eta_ms != null ? "~" + fmt(st.eta_ms) : "";
    li.innerHTML = '<span class="s"></span><span class="n"></span><span class="t"></span>';
    li.children[0].textContent = icon[st.state] || "";
    li.children[1].textContent = st.label || st.step;
    li.children[2].textContent = t;
    ol.appendChild(li);
  }
  const sub = document.getElementById("sub");
  if (s.state === "booting") {
    sub.textContent = "Booting for " + fmt(s.elapsed_ms) + (s.eta_ms != null ? ", usually ~" + fmt(s.eta_ms) : "") + ". This page reloads when it is ready.";
  }
  if (s.state === "failed") {
    document.getElementById("h").textContent = "Could not start " + s.project + " / " + s.worktree;
    sub.className = "err";
    sub.textContent = s.error || "The boot failed.";
    const f = document.getElementById("fail");
    f.textContent = "";
    if (s.log_tail) { const pre = document.createElement("pre"); pre.textContent = s.log_tail; f.appendChild(pre); }
    return false;
  }
  return true;
}
async function poll() {
  if (navigating) return;
  try {
    const r = await fetch("/__pwt/boot", {cache: "no-store"});
    const s = await r.json();
    if (render(s) === false) { if (!navigating) setTimeout(poll, 5000); return; }
  } catch (_) {}
  setTimeout(poll, 1000);
}
if (render(initial) !== false) setTimeout(poll, 1000); else setTimeout(poll, 5000);
</script>
</body></html>
`;
}

// --------------------------------------------------------------- remote

// Remote mode: the router serves a VPS behind a TLS proxy (Caddy, a tunnel)
// that authenticates people. Off by default; on a laptop every client is
// the person, so nothing below changes there.
const remoteMode = () => config("remote") === "true";

function bareAddr(a) {
  return String(a || "").replace(/^::ffff:/, "");
}

function isLoopback(a) {
  a = bareAddr(a);
  return a === "::1" || a.startsWith("127.");
}

function ipv4ToInt(a) {
  const p = a.split(".").map(Number);
  if (p.length !== 4 || p.some((n) => !(n >= 0 && n <= 255))) return null;
  return ((p[0] << 24) | (p[1] << 16) | (p[2] << 8) | p[3]) >>> 0;
}

// Is the peer one of trusted_proxies (IPs, or IPv4 CIDRs)?
function trustedPeer(req) {
  const peer = bareAddr(req.socket.remoteAddress);
  for (const entry of String(config("trusted_proxies") || "").split(",").map((s) => s.trim()).filter(Boolean)) {
    if (!entry.includes("/")) {
      if (bareAddr(entry) === peer) return true;
      continue;
    }
    const [net, bits] = entry.split("/");
    const n = ipv4ToInt(net);
    const p = ipv4ToInt(peer);
    const b = Number(bits);
    if (n === null || p === null || !(b >= 0 && b <= 32)) continue;
    const mask = b === 0 ? 0 : (0xffffffff << (32 - b)) >>> 0;
    if ((n & mask) === (p & mask)) return true;
  }
  return false;
}

// The person at this machine, not someone through a proxy: loopback peer
// and no forwarding header. In remote mode only they see the status page.
function localRequest(req) {
  return isLoopback(req.socket.remoteAddress) && !req.headers["x-forwarded-for"] && !req.headers.forwarded;
}

// Listen addresses outside loopback need trusted_proxies in remote mode
// (pwt router config refuses it too; this covers a hand-edited config)
function remoteListenProblem() {
  if (!remoteMode() || String(config("trusted_proxies") || "").trim()) return "";
  const outside = listenAddrs().filter((a) => !(a === "localhost" || a === "::1" || a.startsWith("127.")));
  return outside.length ? `remote mode refuses to listen on ${outside.join(",")} without trusted_proxies` : "";
}

// ---------------------------------------------------------------- proxy

const agent = new http.Agent({ keepAlive: true, maxSockets: 256 });
const HOP = ["connection", "keep-alive", "proxy-connection", "upgrade"];

function forwardedHeaders(req, publicPort) {
  const h = { ...req.headers };
  for (const k of HOP) delete h[k];
  // Remote: forwarding headers from anyone but a trusted proxy are forged
  // until proven otherwise (X-Forwarded-Proto: https from a client, say)
  if (remoteMode() && !trustedPeer(req)) {
    for (const k of ["x-forwarded-for", "x-forwarded-host", "x-forwarded-proto", "x-forwarded-port", "forwarded"]) delete h[k];
  }
  const remote = req.socket.remoteAddress || "";
  h["x-forwarded-for"] = h["x-forwarded-for"] ? `${h["x-forwarded-for"]}, ${remote}` : remote;
  if (!h["x-forwarded-host"] && req.headers.host) h["x-forwarded-host"] = req.headers.host;
  if (!h["x-forwarded-proto"]) h["x-forwarded-proto"] = "http";
  if (!h["x-forwarded-port"] && publicPort) h["x-forwarded-port"] = String(publicPort);
  return h;
}

function proxyHttp(inst, addr, req, res, done) {
  const preq = http.request(
    { ...(addr === "unix" ? { socketPath: inst.socket } : { host: addr, port: inst.port }), method: req.method, path: req.url, headers: forwardedHeaders(req, inst.publicPort), agent: addr === "unix" ? undefined : agent },
    (pres) => {
      const headers = { ...pres.headers };
      delete headers.connection;
      delete headers["keep-alive"];
      res.writeHead(pres.statusCode || 502, pres.statusMessage, headers);
      pres.pipe(res);
      pres.on("error", () => res.destroy());
    }
  );
  preq.on("error", (e) => {
    sendText(res, 502, `pwt router: ${inst.project}/${inst.worktree} on ${inst.socket || `port ${inst.port}`} failed: ${e.message}`);
    done();
  });
  req.pipe(preq);
  res.on("close", () => {
    if (!res.writableFinished) preq.destroy();
    done();
  });
}

// What a machine reads on a request that found no server: the state, and
// the command that waits for it (the same one `pwt servers --json` gives)
function stateHeaders(inst, b) {
  return { "X-Pwt-State": b && b.state === "failed" ? "failed" : "booting" };
}

function wakeCommand(inst) {
  if (inst.project === REGISTRY) return `pwt router wake ${inst.worktree} --wait`;
  return `pwt --project ${inst.project} wake ${inst.worktree} --wait`;
}

// A name two or more worktrees claim (a ticket with two branches, say):
// 300 with each worktree's own URL, as a page for a browser and as lines
// for anything else. Nothing is started: the choice is the person's.
function serveChoices(host, req, res) {
  const port = req.socket.localPort;
  const choices = ambiguous.get(host).map((k) => instances.get(k)).filter(Boolean).map((inst) => {
    const own = [...hosts.entries()].find(([h, k]) => k === inst.key && !ambiguous.has(h));
    const url = own ? `http://${own[0]}:${port}${req.url}` : `http://localhost:${inst.publicPort}${req.url}`;
    return { inst, url };
  });
  const headers = { "Cache-Control": "no-store", "X-Pwt-State": "ambiguous" };
  if (wantsHtml(req)) {
    const items = choices.map((c) => `<li><a href="${escapeHtml(c.url)}">${escapeHtml(c.inst.project)} / ${escapeHtml(c.inst.worktree)}</a></li>`).join("");
    res.writeHead(300, { "Content-Type": "text/html; charset=utf-8", ...headers });
    res.end(`<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>${escapeHtml(host)}</title>
<style>:root{color-scheme:light dark}body{margin:0;font:15px/1.5 system-ui,sans-serif}main{max-width:560px;margin:12vh auto;padding:0 16px}li{margin:6px 0}</style></head>
<body><main><h1>${escapeHtml(host)}</h1><p>More than one worktree answers to this name. Pick one:</p><ul>${items}</ul></main></body></html>`);
    return;
  }
  sendText(res, 300, `pwt router: ${host} is claimed by ${choices.length} worktrees; pick one:\n${choices.map((c) => `${c.url}  (${c.inst.project}/${c.inst.worktree})`).join("\n")}`, headers);
}

async function serveInstance(inst, req, res) {
  if (req.url === "/__pwt/boot" || req.url.startsWith("/__pwt/boot?")) {
    sendJson(res, 200, bootStatus(inst, Boolean(await probeInst(inst))));
    return;
  }
  const counted = counts(req);
  const done = counted ? begin(inst) : () => {};
  let addr = await probeInst(inst);
  if (!addr && !counted && !boots.has(inst.key)) {
    sendText(res, 503, asleepCommand(inst), { "Retry-After": "30", "X-Pwt-State": "asleep" });
    return;
  }
  if (!addr) {
    const b = wake(inst);
    if (wantsHtml(req)) {
      const page = bootPage(inst, bootStatus(inst, false));
      res.writeHead(503, { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store", "Retry-After": "2", ...stateHeaders(inst, b) });
      res.end(page);
      done();
      return;
    }
    const holdMs = configNumber("hold_seconds") * 1000;
    addr = await Promise.race([b.ready, new Promise((r) => setTimeout(() => r(null), holdMs))]);
    if (!addr) {
      const failed = b.state === "failed";
      sendText(
        res,
        503,
        failed
          ? `pwt router: ${inst.project}/${inst.worktree} failed to start: ${b.error}\nlog: pwt --project ${inst.project} logs ${inst.worktree}\nretry: ${wakeCommand(inst)}`
          : `pwt router: ${inst.project}/${inst.worktree} is still starting\nwait for it: ${wakeCommand(inst)}`,
        { "Retry-After": failed ? "30" : "5", ...stateHeaders(inst, b) }
      );
      done();
      return;
    }
  }
  proxyHttp(inst, addr, req, res, done);
}

async function serveUpgrade(inst, req, socket, head) {
  socket.on("error", () => socket.destroy());
  const counted = counts(req);
  if (counted) socket.on("close", begin(inst));
  let addr = await probeInst(inst);
  if (!addr && !counted && !boots.has(inst.key)) {
    socket.end(`HTTP/1.1 503 Service Unavailable\r\nRetry-After: 30\r\nX-Pwt-State: asleep\r\nConnection: close\r\n\r\n`);
    return;
  }
  if (!addr) {
    const b = wake(inst);
    const holdMs = configNumber("hold_seconds") * 1000;
    addr = await Promise.race([b.ready, new Promise((r) => setTimeout(() => r(null), holdMs))]);
    if (!addr) {
      socket.end(`HTTP/1.1 503 Service Unavailable\r\nRetry-After: 5\r\nX-Pwt-State: ${stateHeaders(inst, b)["X-Pwt-State"]}\r\nConnection: close\r\n\r\n`);
      return;
    }
  }
  const backend = net.connect(addr === "unix" ? { path: inst.socket } : { host: addr, port: inst.port }, () => {
    const h = forwardedHeaders(req, inst.publicPort);
    h.connection = "Upgrade";
    h.upgrade = req.headers.upgrade;
    let raw = `${req.method} ${req.url} HTTP/${req.httpVersion}\r\n`;
    for (const [k, v] of Object.entries(h)) {
      for (const one of Array.isArray(v) ? v : [v]) raw += `${k}: ${one}\r\n`;
    }
    backend.write(raw + "\r\n");
    if (head && head.length) backend.write(head);
    socket.pipe(backend).pipe(socket);
  });
  backend.on("error", () => socket.destroy());
  backend.on("close", () => socket.destroy());
  socket.on("close", () => backend.destroy());
}

// ------------------------------------------------------------ listeners

const listenAddrs = () =>
  String(process.env.PWT_ROUTER_LISTEN || config("listen"))
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);

// publicPort -> { key, servers: [http.Server], error }
const portListeners = new Map();

function makeServer(resolveInst) {
  const server = http.createServer(async (req, res) => {
    try {
      const inst = await resolveInst(req);
      if (!inst) return; // resolveInst answered already
      await serveInstance(inst, req, res);
    } catch (e) {
      log(`request error: ${e.stack || e}`);
      sendText(res, 500, "pwt router: internal error");
    }
  });
  server.on("upgrade", async (req, socket, head) => {
    try {
      const inst = await resolveInst(req, socket);
      if (!inst) return;
      await serveUpgrade(inst, req, socket, head);
    } catch (e) {
      log(`upgrade error: ${e.stack || e}`);
      socket.destroy();
    }
  });
  server.keepAliveTimeout = 5000;
  return server;
}

// Bind one http.Server per address. A missing ::1 (containers without IPv6)
// is fine; failing every address is reported to the caller.
function bindAll(port, resolveInst) {
  return new Promise((resolve) => {
    const addrs = listenAddrs();
    const servers = [];
    const errors = [];
    let pending = addrs.length;
    for (const a of addrs) {
      const s = makeServer(resolveInst);
      s.once("error", (e) => {
        errors.push(`${a}: ${e.code || e.message}`);
        if (--pending === 0) resolve({ servers, errors });
      });
      s.listen(port, a, () => {
        servers.push(s);
        if (--pending === 0) resolve({ servers, errors });
      });
    }
  });
}

// Resolves once every new public port has bound (or failed to)
function syncListeners() {
  const binds = [];
  const wanted = new Map();
  for (const inst of instances.values()) if (inst.publicPort) wanted.set(inst.publicPort, inst.key);
  for (const [port, l] of portListeners) {
    if (wanted.get(port) !== l.key) {
      for (const s of l.servers) s.close();
      portListeners.delete(port);
    }
  }
  for (const [port, key] of wanted) {
    const l = portListeners.get(port);
    if (l && (l.servers.length || l.binding || Date.now() - l.failedAt < REFRESH_MS)) continue;
    const entry = { key, servers: [], binding: true, error: "" };
    portListeners.set(port, entry);
    const bound = bindAll(port, async (req, socket) => {
      const inst = instances.get(key);
      if (inst) return inst;
      if (socket) socket.destroy();
      return null;
    }).then(({ servers, errors }) => {
      entry.binding = false;
      entry.servers = servers;
      if (!servers.length) {
        entry.error = errors.join(", ");
        entry.failedAt = Date.now();
        const inst = instances.get(key);
        log(`port ${port} (${inst ? `${inst.project}/${inst.worktree}` : key}): cannot listen: ${entry.error}`);
      }
    });
    binds.push(bound);
  }
  return Promise.all(binds);
}

// The router's own port: status page, and Host routing when enabled
async function resolveMain(req, socketOrRes) {
  if (config("host_routing") === "true") {
    let inst = instanceForHost(req.headers.host);
    if (!inst && Date.now() - lastRefresh > 3000) {
      await refreshRoutes();
      inst = instanceForHost(req.headers.host);
    }
    if (inst) return inst;
  }
  return null;
}

function statusPayload() {
  const list = [];
  for (const inst of instances.values()) {
    const a = activity.get(inst.key);
    const l = portListeners.get(inst.publicPort);
    list.push({
      project: inst.project,
      worktree: inst.worktree,
      port: inst.port,
      public_port: inst.publicPort || null,
      listening_public: Boolean(l && l.servers.length),
      error: (l && l.error) || null,
      booting: boots.has(inst.key) && boots.get(inst.key).state === "booting",
      last_request_epoch: a && a.routed ? Math.floor(a.last / 1000) : null,
      in_flight: a ? a.inFlight : 0,
    });
  }
  return { pid: process.pid, instances: list };
}

async function startMain() {
  const port = Number(process.env.PWT_ROUTER_PORT || config("port"));
  const problem = remoteListenProblem();
  if (problem) {
    console.error(`[pwt router] ${problem} (pwt router config trusted_proxies <ip>)`);
    process.exit(1);
  }
  const { servers, errors } = await bindAll(port, async (req, socket) => {
    const inst = await resolveMain(req);
    if (inst) return inst;
    if (socket) {
      socket.end("HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n");
      return null;
    }
    return null;
  });
  if (!servers.length) {
    console.error(`[pwt router] cannot listen on port ${port}: ${errors.join(", ")}`);
    process.exit(1);
  }
  // Requests the resolver did not claim: status page / JSON / 404
  for (const s of servers) {
    s.removeAllListeners("request");
    s.on("request", async (req, res) => {
      try {
        // A load balancer's health check: the router is up (any Host)
        if (req.url === "/__pwt/health") return sendJson(res, 200, { ok: true, pid: process.pid, routes: instances.size });
        const inst = await resolveMain(req);
        if (inst) return serveInstance(inst, req, res);
        if (config("host_routing") === "true" && req.headers.host && ambiguous.has(bareHost(req.headers.host))) {
          return serveChoices(bareHost(req.headers.host), req, res);
        }
        if (config("host_routing") === "true" && req.headers.host) {
          const h = bareHost(req.headers.host);
          const domain = String(config("domain") || "localhost").toLowerCase();
          if (h.endsWith("." + domain) && (await serveDiscovery(h, req, res))) return;
        }
        // Remote: worktree names and ports are for the person at the machine
        if (remoteMode() && !localRequest(req)) return sendText(res, 404, "pwt router: not found");
        if (req.url === "/__pwt/status") return sendJson(res, 200, statusPayload());
        if (config("host_routing") === "true" && req.headers.host && !/^(localhost|127\.0\.0\.1|\[::1\])(:\d+)?$/.test(req.headers.host)) {
          return sendText(res, 404, `pwt router: no worktree answers to ${req.headers.host}`);
        }
        const rows = statusPayload()
          .instances.map((i) => `${String(i.public_port || "-").padEnd(7)} ${i.project}/${i.worktree} -> ${i.port}${i.error ? `  (${i.error})` : ""}`)
          .join("\n");
        sendText(res, 200, `pwt router (pid ${process.pid})\n\n${rows || "(no worktrees)"}`);
      } catch (e) {
        log(`request error: ${e.stack || e}`);
        sendText(res, 500, "pwt router: internal error");
      }
    });
  }
  mainServers = servers;
  log(`listening on ${listenAddrs().join(",")} port ${port}`);
}

let mainServers = [];

// ------------------------------------------------------------- discovery

// A name no route answers to, under the router's domain, may still be a
// ticket, a PR or a branch of a known project: pwt resolves it by the
// project's Pwtfile rules. Creating a worktree costs disk and setup time,
// so it happens only when the Pwtfile says DISCOVERY_CREATE=confirm (a
// button, POSTed back with this router's token from the same origin) or
// auto (a navigation the person made: Sec-Fetch-Site none or same-origin;
// a request another site's page fires never creates anything).
const discoveryToken = require("crypto").randomBytes(16).toString("hex");
const resolved = new Map(); // host -> { at, value }
const creating = new Map(); // host -> { branch, state: "creating"|"failed", error }

async function resolveHost(host) {
  const hit = resolved.get(host);
  if (hit && Date.now() - hit.at < 10000) return hit.value;
  const { code, out } = await runPwt(["router", "resolve", host, "--json"], 60000);
  let value = null;
  try {
    value = JSON.parse(out.trim().split("\n").pop());
  } catch (e) {
    if (code !== 3) log(`resolve ${host} failed (exit ${code}): ${lastMeaningfulLine(out)}`);
  }
  resolved.set(host, { at: Date.now(), value });
  return value;
}

function discoverCommand(r, branch) {
  return `pwt --project ${r.project} router discover ${r.host} --create ${branch}`;
}

function startCreate(r, branch) {
  if (creating.has(r.host) && creating.get(r.host).state === "creating") return;
  const job = { branch, state: "creating", error: "" };
  creating.set(r.host, job);
  log(`discover ${r.host}: creating a worktree for ${r.project} ${branch}`);
  runPwt(["router", "discover", r.host, "--create", branch], 600000).then(({ code, out }) => {
    resolved.delete(r.host);
    if (code === 0) {
      creating.delete(r.host);
      log(`discover ${r.host}: created ${lastMeaningfulLine(out)}`);
      refreshRoutes();
    } else {
      job.state = "failed";
      job.error = lastMeaningfulLine(out);
      log(`discover ${r.host}: create failed (exit ${code}): ${job.error}`);
    }
  });
}

function discoveryPage(title, lines, extra) {
  return `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">${extra || ""}
<title>${escapeHtml(title)}</title><style>:root{color-scheme:light dark}body{margin:0;font:15px/1.5 system-ui,sans-serif}main{max-width:620px;margin:12vh auto;padding:0 16px}li{margin:6px 0}code{font-size:13px}button{font:inherit}</style></head>
<body><main><h1>${escapeHtml(title)}</h1>${lines.join("\n")}</main></body></html>`;
}

function sendDiscovery(req, res, status, state, title, textLines, htmlLines, headers, htmlExtra) {
  const h = { "Cache-Control": "no-store", "X-Pwt-State": state, ...(headers || {}) };
  if (wantsHtml(req)) {
    res.writeHead(status, { "Content-Type": "text/html; charset=utf-8", ...h });
    res.end(discoveryPage(title, htmlLines, htmlExtra));
    return;
  }
  sendText(res, status, `pwt router: ${title}\n${textLines.join("\n")}`, h);
}

function readBody(req, limit) {
  return new Promise((resolve) => {
    let b = "";
    req.on("data", (c) => {
      b += c;
      if (b.length > limit) req.destroy();
    });
    req.on("end", () => resolve(b));
    req.on("error", () => resolve(""));
  });
}

async function serveDiscovery(host, req, res) {
  const r = await resolveHost(host);
  if (!r || !r.project) return false;
  const port = req.socket.localPort;
  const origin = `http://${host}:${port}`;
  const job = creating.get(host);

  // confirm: the button posts back here
  if (req.method === "POST" && req.url.split("?")[0] === "/__pwt/discover") {
    const form = new URLSearchParams(await readBody(req, 4096));
    if (r.create !== "confirm" || req.headers.origin !== origin || form.get("token") !== discoveryToken) {
      sendText(res, 403, "pwt router: refused (not this page's own form)", { "X-Pwt-State": "undiscovered" });
      return true;
    }
    const branch = form.get("branch") || "";
    if (!r.candidates.some((c) => c.branch === branch && !c.worktree)) {
      sendText(res, 400, `pwt router: ${branch} is not a branch ${host} resolves to`, { "X-Pwt-State": "undiscovered" });
      return true;
    }
    startCreate(r, branch);
    res.writeHead(303, { Location: "/", "Cache-Control": "no-store", "X-Pwt-State": "creating" });
    res.end();
    return true;
  }

  if (job) {
    const failed = job.state === "failed";
    sendDiscovery(req, res, 503, failed ? "failed" : "creating",
      failed ? `${host}: creating the worktree failed` : `${host}: creating the worktree for ${job.branch}`,
      failed ? [job.error, `retry: ${discoverCommand(r, job.branch)}`] : ["setup is running; the server starts after it"],
      failed ? [`<p>${escapeHtml(job.error)}</p><p>Retry: <code>${escapeHtml(discoverCommand(r, job.branch))}</code></p>`]
             : [`<p>Running the project's setup for <code>${escapeHtml(job.branch)}</code>. This page reloads when it is done.</p>`],
      { "Retry-After": failed ? "30" : "3" }, failed ? "" : '<meta http-equiv="refresh" content="3">');
    if (failed) creating.delete(host);
    return true;
  }

  const cands = r.candidates || [];
  if (cands.length === 0) {
    sendDiscovery(req, res, 404, "undiscovered", `${host}: no branch for ${r.label}`,
      [`read as a ${r.kind} of ${r.project}; nothing on origin matches`, `check: pwt --project ${r.project} router resolve ${host}`],
      [`<p>Read as a ${escapeHtml(r.kind)} of <b>${escapeHtml(r.project)}</b>, nothing on <code>origin</code> matches.</p>`,
       `<p>Rules: <code>TICKET_PATTERN</code>, <code>ticket_branches()</code> and <code>pr_branch()</code> in the Pwtfile; then <code>git fetch origin</code>.</p>`]);
    return true;
  }

  const ownUrl = (wt) => {
    const inst = instances.get(`${r.project}\t${wt}`);
    if (!inst) return null;
    const own = [...hosts.entries()].find(([h, k]) => k === inst.key && !ambiguous.has(h));
    return own ? `http://${own[0]}:${port}${req.url}` : `http://localhost:${inst.publicPort}${req.url}`;
  };

  if (cands.length === 1 && cands[0].worktree) {
    let url = ownUrl(cands[0].worktree);
    if (!url) {
      await refreshRoutes();
      url = ownUrl(cands[0].worktree);
    }
    if (url) {
      res.writeHead(302, { Location: url, "Cache-Control": "no-store", "X-Pwt-State": "discovered" });
      res.end();
      return true;
    }
  }

  const canCreate = (c) => !c.worktree;
  if (cands.length > 1) {
    sendDiscovery(req, res, 300, "ambiguous", `${host}: ${cands.length} branches for ${r.label}`,
      cands.map((c) => c.worktree ? `${ownUrl(c.worktree) || c.worktree}  (${c.branch})` : `${c.branch}  (no worktree: ${discoverCommand(r, c.branch)})`),
      [`<p>More than one branch answers to <b>${escapeHtml(r.label)}</b>. Pick one:</p><ul>` +
        cands.map((c) => c.worktree
          ? `<li><a href="${escapeHtml(ownUrl(c.worktree) || "#")}">${escapeHtml(c.branch)}</a> (${escapeHtml(c.worktree)})</li>`
          : `<li><code>${escapeHtml(c.branch)}</code> ${r.create === "confirm" ? createButton(c.branch) : `<br><code>${escapeHtml(discoverCommand(r, c.branch))}</code>`}</li>`).join("") + "</ul>"]);
    return true;
  }

  const branch = cands[0].branch;
  if (r.create === "auto") {
    const site = req.headers["sec-fetch-site"];
    if (site && site !== "none" && site !== "same-origin") {
      sendDiscovery(req, res, 403, "undiscovered", `${host}: not created from another site`,
        [`a request from another site cannot create a worktree; open ${origin} yourself`],
        [`<p>A request from another site cannot create a worktree. Open <code>${escapeHtml(origin)}</code> yourself.</p>`]);
      return true;
    }
    startCreate(r, branch);
    return serveDiscovery(host, req, res);
  }
  sendDiscovery(req, res, 404, "undiscovered", `${host}: ${branch} has no worktree yet`,
    [r.create === "confirm" ? `open ${origin} in a browser to create it` : `creating is off: DISCOVERY_CREATE=confirm or auto in the Pwtfile`,
     `or run: ${discoverCommand(r, branch)}`],
    [`<p><code>${escapeHtml(branch)}</code> has no worktree yet.</p>`,
     r.create === "confirm" ? createButton(branch)
       : `<p>Creating one from here is off. Turn it on with <code>DISCOVERY_CREATE=confirm</code> (a button) or <code>DISCOVERY_CREATE=auto</code> in the Pwtfile, or run:</p><p><code>${escapeHtml(discoverCommand(r, branch))}</code></p>`]);
  return true;
}

function createButton(branch) {
  return `<form method="post" action="/__pwt/discover"><input type="hidden" name="token" value="${discoveryToken}"><input type="hidden" name="branch" value="${escapeHtml(branch)}"><button type="submit">Create the worktree for ${escapeHtml(branch)}</button></form>`;
}

// ------------------------------------------------------------- idle stop

const stopping = new Set();

async function idleTick() {
  const idleMin = configNumber("idle_minutes");
  if (!(idleMin > 0)) return;
  const now = Date.now();
  for (const inst of instances.values()) {
    if (inst.worktree === "@") continue;
    const windowMs = inst.idleSeconds === null || isNaN(inst.idleSeconds) ? idleMin * 60000 : inst.idleSeconds * 1000;
    if (!(windowMs > 0)) continue;
    applyTouch(inst);
    const a = activity.get(inst.key);
    // Only servers people reach through the router: one used directly on
    // its own port (an agent's test run) shows no traffic here.
    if (!a || !a.routed || a.inFlight > 0) continue;
    if (now - a.last < windowMs) continue;
    if (stopping.has(inst.key) || boots.has(inst.key)) continue;
    if (!(await probeInst(inst))) {
      a.routed = false;
      continue;
    }
    stopping.add(inst.key);
    const stopArgs = inst.project === REGISTRY
      ? ["router", "sleep", inst.worktree, "--idle"]
      : ["--project", inst.project, "servers", "stop", inst.worktree, "--idle"];
    runPwt(stopArgs, 60000).then(({ code, out }) => {
      stopping.delete(inst.key);
      if (code === 0) {
        log(`idle stop ${inst.project}/${inst.worktree} after ${Math.round(windowMs / 60000)} min`);
        a.routed = false;
      } else if (code === 3) {
        // Not a pwt job (a foreground server): leave it alone for good
        a.routed = false;
      } else {
        // Busy (exit 4) or failed: look again after another idle window
        a.last = Date.now();
        log(`idle stop ${inst.project}/${inst.worktree} skipped (exit ${code}): ${lastMeaningfulLine(out)}`);
      }
    });
  }
}

// ------------------------------------------------------------------ main

function restoreActivity() {
  try {
    for (const line of fs.readFileSync(ACTIVITY_FILE, "utf8").split("\n")) {
      const [project, worktree, last] = line.split("\t");
      if (!project || !worktree) continue;
      activity.set(`${project}\t${worktree}`, { last: Number(last) * 1000 || Date.now(), inFlight: 0, routed: true });
    }
  } catch (_) {}
}

function shutdown() {
  activityDirty = true;
  writeActivity();
  for (const s of mainServers) s.close();
  for (const l of portListeners.values()) for (const s of l.servers) s.close();
  process.exit(0);
}

process.on("SIGTERM", shutdown);
process.on("SIGINT", shutdown);
process.on("SIGHUP", () => refreshRoutes());

(async () => {
  restoreActivity();
  await startMain();
  await refreshRoutes();
  // `pwt router up` returns once this exists: every public port is open
  try {
    fs.writeFileSync(path.join(ROUTER_DIR, "ready"), `${process.pid}\n`);
  } catch (_) {}
  setInterval(refreshRoutes, REFRESH_MS).unref();
  setInterval(writeActivity, 2000).unref();
  setInterval(() => idleTick().catch((e) => log(`idle tick: ${e.message}`)), IDLE_TICK_MS);
})();
