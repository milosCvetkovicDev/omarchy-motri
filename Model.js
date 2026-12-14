.pragma library

// Validation, state and decisions for Motri (pure functions; tests/tst_model.qml).
// Everything bin/llama-info.sh prints is treated as untrusted even though the helper already
// re-shapes it: a closed schema, finite numbers in range, short strings without control or bidi
// characters, identifiers from an allowlisted alphabet. plain() additionally removes < > & for
// the host-rendered sinks (WidgetButton text and tooltip) whose text format a plugin cannot set.

// Characters accepted from the helper per poll. Its worst case (4 servers, 16 models each, 4 of
// them with slots, metrics and props) is about 60 KiB; a normal answer is 1-3 KiB.
var MAX_OUTPUT = 262144
var MAX_SERVERS = 4
var MAX_MODELS = 16
// A step's command must report back, and a release step (unload or stop) must show in a poll,
// within this
var SWAP_TIMEOUT_MS = 90000
// Shown when a port without a unit has nothing to start it with (no or no valid serverProgram)
var NO_PROGRAM = "No server program: set serverProgram to start a port without a unit."
// Shown when a click on a model row is dropped (LlamaChip.qml)
var LIST_CHANGED = "The model list changed under the click, so nothing ran. Click again."

// "skipped": the helper did not ask this port (its shared time budget ran out)
var SERVER = ["ready", "loading", "foreign", "off", "timeout", "skipped", "error"]
var UNIT_STATE = ["active", "activating", "deactivating", "reloading", "failed", "inactive", "unknown"]
var ENDPOINT_STATE = ["ok", "disabled", "auth", "unavailable"]
var MODES = ["bar", "props", "full"]
var MODEL_STATUS = ["unloaded", "loading", "loaded", "sleeping", "downloading", "incomplete", "unknown"]
var METRIC_KEYS = [
  "prompt_tokens_total", "prompt_seconds_total", "prompt_tokens_seconds",
  "tokens_predicted_total", "tokens_predicted_seconds_total", "predicted_tokens_seconds",
  "requests_processing", "requests_deferred", "n_tokens_max", "n_decode_total"
]

// C0/C1 controls, soft hyphen, Arabic letter mark, zero-width and bidi marks, line and paragraph
// separators, bidi embeddings and isolates, invisible operators, BOM
var CONTROL = /[\u0000-\u001f\u007f-\u009f\u00ad\u061c\u200b-\u200f\u2028-\u202e\u2060-\u2064\u2066-\u2069\ufeff]/g
var IDENT = /^[A-Za-z0-9][A-Za-z0-9._:\/+-]{0,127}$/
// Unit names from the `units` setting, the same rule as the helpers: they must start with
// "llama" (no other user service can be aimed at), no dots, no @, no path (".service" is added)
var UNIT_NAME = /^llama[A-Za-z0-9_-]{0,59}$/
// serverProgram: "/" or "~/", then allowlisted characters only (segments are checked apart)
var PROGRAM = /^(~\/|\/)[A-Za-z0-9._\/+-]+$/
// The widget's own transient unit for a port without a unit: this prefix plus the port. The same
// name is built in bin/llama-info.sh and bin/llama-ctl.sh (3.0.0; 2.x used milos-llama-server-).
var TRANSIENT_PREFIX = "motri-llama-server-"
// Unit names read from a process's cgroup (display only)
var OWNER_NAME = /^[A-Za-z0-9][A-Za-z0-9_.@-]{0,63}$/
var BUILD = /^[A-Za-z0-9._-]{1,64}$/

var HOLD_SINGLE = ["loading", "starting", "ready", "idle", "generating", "prefill"]
var HOLD_MODEL = ["loaded", "loading", "sleeping"]   // a sleeping model reloads on the next request
var RUNNING_UNIT = ["active", "activating", "reloading"]
var SETTLED_UNIT = ["inactive", "failed"]
// Single-server states that say nothing about the GPU: the port did not answer fully
var UNKNOWN_STATES = ["timeout", "skipped", "error", "foreign", "norole"]
// What the helpers may keep from the shell's environment (S-09): systemctl --user and
// notify-send need the runtime dir and the session bus; nothing else is passed on
var ENV_KEEP = ["HOME", "USER", "LOGNAME", "LANG", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS",
                "WAYLAND_DISPLAY", "DISPLAY", "XDG_CURRENT_DESKTOP"]

function isObject(x) {
  return x !== null && typeof x === "object" && !Array.isArray(x)
}

function has(o, k) {
  return Object.prototype.hasOwnProperty.call(o, k)
}

function num(x, lo, hi) {
  return typeof x === "number" && isFinite(x) && x >= lo && x <= hi ? x : null
}

function clampInt(x, lo, hi, fallback) {
  var n = typeof x === "number" ? x : parseInt(String(x), 10)
  if (!isFinite(n)) return fallback
  n = Math.round(n)
  return n < lo ? lo : (n > hi ? hi : n)
}

function txt(x, max) {
  if (typeof x !== "string") return ""
  return x.replace(CONTROL, "").slice(0, max)
}

function ident(x) {
  return typeof x === "string" && IDENT.test(x) ? x : ""
}

// For host-rendered sinks: no markup characters, no controls, bounded.
function plain(x, max) {
  return txt(String(x), max * 2).replace(/[<>&]/g, "").slice(0, max)
}

function oneOf(x, list, fallback) {
  return list.indexOf(x) >= 0 ? x : fallback
}

// ---- settings ----

// "8080,9931" -> {ports: [8080, 9931], error: ""}. Spaces around entries are allowed, duplicates
// dropped, at most 4 ports; anything else is refused as a whole.
function parsePorts(x) {
  var bad = { ports: [], error: "invalid ports" }
  if (typeof x === "number") x = String(x)
  if (typeof x !== "string" || x.length > 64) return bad
  var parts = x.split(",")
  var out = []
  for (var i = 0; i < parts.length; i++) {
    var t = parts[i].trim()
    if (!/^[0-9]{1,5}$/.test(t)) return bad
    var n = parseInt(t, 10)
    if (n < 1 || n > 65535) return bad
    if (out.indexOf(n) < 0) out.push(n)
  }
  if (out.length < 1 || out.length > MAX_SERVERS) return bad
  return { ports: out, error: "" }
}

// "9931=llama" -> {map: {"9931": "llama"}, error: ""}; "" means no mapping.
function parseUnits(x) {
  var bad = { map: {}, error: "invalid units" }
  if (x === undefined || x === "") return { map: {}, error: "" }
  if (typeof x !== "string" || x.length > 512) return bad
  if (x.trim() === "") return { map: {}, error: "" }
  var map = {}
  var parts = x.split(",")
  for (var i = 0; i < parts.length; i++) {
    var e = parts[i]
    var eq = e.indexOf("=")
    if (eq < 0) return bad
    var k = e.slice(0, eq).trim()
    var v = e.slice(eq + 1).trim()
    if (!/^[0-9]{1,5}$/.test(k) || !UNIT_NAME.test(v)) return bad
    var n = parseInt(k, 10)
    if (n < 1 || n > 65535 || has(map, String(n))) return bad
    map[String(n)] = v
  }
  return { map: map, error: "" }
}

// The units argument for the helpers, rebuilt from the validated map
function unitsArg(map) {
  var out = []
  for (var k in map) if (has(map, k)) out.push(k + "=" + map[k])
  return out.join(",")
}

function unitFor(port, map) {
  var k = String(port)
  if (map && has(map, k) && UNIT_NAME.test(map[k])) return { name: map[k], kind: "service" }
  return { name: TRANSIENT_PREFIX + port, kind: "transient" }
}

// serverProgram: the one program a start runs for a port without a unit (owner pick 2026-12-10).
// "" (the default) means none: such a port offers no start. Otherwise an absolute or ~/ path from
// [A-Za-z0-9._/+-], no empty, . or .. segment, at most 256 characters, and no arguments (the port
// reaches the program in LLAMA_ARG_PORT). llama-ctl.sh repeats this check and then checks the file
// itself (resolved, executable, owned by the user or root, nothing on its path writable by others).
function parseProgram(x) {
  var bad = { program: "", error: "invalid serverProgram" }
  if (x === undefined || x === "") return { program: "", error: "" }
  if (typeof x !== "string" || x.length > 512) return bad
  var t = x.trim()
  if (t === "") return { program: "", error: "" }
  if (t.length > 256 || !PROGRAM.test(t)) return bad
  var rest = t.charAt(0) === "~" ? t.slice(2) : t.slice(1)
  var segs = rest.split("/")
  for (var i = 0; i < segs.length; i++)
    if (segs[i] === "" || segs[i] === "." || segs[i] === "..") return bad
  return { program: t, error: "" }
}

// The helper's arguments after its path. A unit goes to start, stop, restart and logs of a mapped
// port; the program only to start, restart and check of a port without one (check always takes
// the program). null: nothing to start.
function ctlArgs(action, port, model, unitsMap, program) {
  var argv = [action, String(port)]
  if (action === "load" || action === "unload") return argv.concat([model])
  var u = unitFor(port, unitsMap)
  if (u.kind === "service" && action !== "check") return argv.concat([u.name])
  if (action !== "start" && action !== "restart" && action !== "check") return argv
  var p = parseProgram(program)
  return p.error === "" && p.program !== "" ? argv.concat([p.program]) : null
}

// A port without a unit and no serverProgram: nothing to start or restart it with
function programMissing(port, unitsMap, program) {
  if (unitFor(port, unitsMap).kind === "service") return false
  var p = parseProgram(program)
  return p.error !== "" || p.program === ""
}

// ---- helper output ----

function vMetrics(x) {
  if (!isObject(x)) return null
  var r = {}
  for (var k = 0; k < METRIC_KEYS.length; k++) r[METRIC_KEYS[k]] = num(x[METRIC_KEYS[k]], 0, 1e15)
  return r
}

function vSlots(x) {
  if (!Array.isArray(x)) return null   // null = unknown (no /slots answer); [] = no slots
  var out = []
  for (var i = 0; i < x.length && out.length < 16; i++) {
    var s = x[i]
    if (!isObject(s)) continue
    out.push({
      id: num(s.id, 0, 1023),
      task: num(s.task, -1, 1e15),
      n_ctx: num(s.n_ctx, 0, 1e8),
      processing: s.processing === true,
      n_decoded: num(s.n_decoded, 0, 1e9),
      n_remain: num(s.n_remain, -1, 1e9)
    })
  }
  return out
}

function vProps(p) {
  if (!isObject(p)) return null
  var levels = []
  if (Array.isArray(p.reasoning)) {
    for (var j = 0; j < p.reasoning.length && levels.length < 8; j++) {
      if (typeof p.reasoning[j] === "string" && /^[a-z_]{1,16}$/.test(p.reasoning[j])) levels.push(p.reasoning[j])
    }
  }
  return {
    alias: ident(p.alias),
    file: ident(p.file),
    n_ctx: num(p.n_ctx, 0, 1e8),
    total_slots: num(p.total_slots, 0, 1024),
    build: typeof p.build === "string" && BUILD.test(p.build) ? p.build : "",
    sleeping: p.sleeping === true,
    vision: p.vision === true,
    audio: p.audio === true,
    reasoning: levels
  }
}

function vModel(m) {
  if (!isObject(m)) return null
  var id = ident(m.id)
  if (!id) return null
  var code = num(m.exitCode, -255, 255)
  return {
    id: id,
    status: oneOf(m.status, MODEL_STATUS, "unknown"),
    failed: m.failed === true,
    exitCode: code !== null && code === Math.floor(code) ? code : null,
    metricsState: oneOf(m.metricsState, ENDPOINT_STATE, "unavailable"),
    slotsState: oneOf(m.slotsState, ENDPOINT_STATE, "unavailable"),
    metrics: vMetrics(m.metrics),
    slots: vSlots(m.slots),
    props: vProps(m.props)
  }
}

// The router entries the helper left out of its list: {count, holding, unknown} as whole numbers
// that add up; null when the helper sent none (then the list counts as complete only when it
// holds every entry); {invalid: true} when it sent something else, which fails closed
function vOmitted(x) {
  if (x === undefined || x === null) return null
  if (!isObject(x)) return { invalid: true }
  function whole(v) { return typeof v === "number" && v === Math.floor(v) && v >= 0 && v <= 1e6 ? v : null }
  var r = { count: whole(x.count), holding: whole(x.holding), unknown: whole(x.unknown) }
  if (r.count === null || r.holding === null || r.unknown === null || r.holding + r.unknown > r.count)
    return { invalid: true }
  return r
}

// One server object of the helper's answer, or null when its port is not a valid integer
function validateServer(o) {
  if (!isObject(o)) return null
  var port = typeof o.port === "number" && o.port === Math.floor(o.port) && o.port >= 1 && o.port <= 65535
    ? o.port : null
  if (port === null) return null
  // A service unit only under the llama rule; anything else is the widget's own transient unit,
  // whose name is built here from the port
  var service = o.unitKind === "service" && typeof o.unit === "string" && UNIT_NAME.test(o.unit)
  var r = {
    port: port,
    server: oneOf(o.server, SERVER, "error"),
    role: o.role === "router" || o.role === "single" ? o.role : "",
    build: typeof o.build === "string" && BUILD.test(o.build) ? o.build : "",
    unit: service ? o.unit : TRANSIENT_PREFIX + port,
    unitKind: service ? "service" : "transient",
    unitState: oneOf(o.unitState, UNIT_STATE, "unknown"),
    owner: typeof o.owner === "string" && OWNER_NAME.test(o.owner) ? o.owner : "",
    ownerSeen: o.ownerSeen === true,
    metricsState: oneOf(o.metricsState, ENDPOINT_STATE, "unavailable"),
    slotsState: oneOf(o.slotsState, ENDPOINT_STATE, "unavailable"),
    metrics: vMetrics(o.metrics),
    slots: vSlots(o.slots),
    props: vProps(o.props),
    modelsState: oneOf(o.modelsState, ENDPOINT_STATE, "unavailable"),
    modelsTotal: num(o.modelsTotal, 0, 1e6),
    modelsOmitted: vOmitted(o.modelsOmitted),
    models: null
  }
  if (r.role === "router" && Array.isArray(o.models)) {
    r.models = []
    var seen = {}
    for (var i = 0; i < o.models.length && r.models.length < MAX_MODELS; i++) {
      var m = vModel(o.models[i])
      if (!m || has(seen, m.id)) continue
      seen[m.id] = true
      r.models.push(m)
    }
  }
  return r
}

// The widget's own units running on a port this poll does not watch (llama-info.sh "unwatched"):
// a list, or null when the helper could not list them or an entry does not fit (fails closed). An
// answer without the field lists none.
var MAX_UNWATCHED = 8
var OWN_UNIT = /^(motri|milos)-llama-server-([0-9]{1,5})$/
function vUnwatched(x) {
  if (x === undefined) return []
  if (!Array.isArray(x)) return null
  var out = []
  for (var i = 0; i < x.length && out.length < MAX_UNWATCHED; i++) {
    var u = x[i]
    var mm = isObject(u) && typeof u.unit === "string" ? OWN_UNIT.exec(u.unit) : null
    var state = isObject(u) ? oneOf(u.state, ["active", "activating", "deactivating", "reloading", "refreshing"], "") : ""
    if (!mm || u.port !== Number(mm[2]) || !(u.port >= 1 && u.port <= 65535) || state === "") return null
    out.push({ port: u.port, unit: u.unit, state: state })
  }
  return out
}

// Why a start, load or restart waits for such a unit ("" when none is listed). The panel cuts a
// flash at 160 characters, so the text stays within them with the stop command whole; the README
// says why such a unit blocks. Stopping is the only advice: adding the port does not always help
// (the port may read another unit's name, and the unit stays listed under it).
function unwatchedWhy(info) {
  var u = info.unwatched
  if (u === null) return "The widget's units on other ports could not be listed, so what holds the GPU is not known."
    + " Nothing was changed; try again in a moment."
  if (!Array.isArray(u) || u.length === 0) return ""
  return u[0].unit + " is " + u[0].state
    + (serverOf(info, u[0].port) ? " on port " + u[0].port + " under another name." : " on unwatched port " + u[0].port + ".")
    + " Stop it: systemctl --user stop " + u[0].unit + ".service. Nothing was changed."
}

function validate(o) {
  if (!isObject(o)) return { error: "unreadable helper output" }
  if (typeof o.error === "string") return { error: txt(o.error, 120) || "helper error" }
  if (o.v !== 3 || !Array.isArray(o.servers)) return { error: "unreadable helper output" }
  var r = { mode: oneOf(o.mode, MODES, "bar"), servers: [], gpu: null, unwatched: vUnwatched(o.unwatched) }
  var ports = []
  for (var i = 0; i < o.servers.length && r.servers.length < MAX_SERVERS; i++) {
    var s = validateServer(o.servers[i])
    if (!s || ports.indexOf(s.port) >= 0) continue
    ports.push(s.port)
    r.servers.push(s)
  }
  if (isObject(o.gpu)) {
    var g = o.gpu
    r.gpu = {
      name: txt(g.name, 64),
      memUsed: num(g.mem_used_mib, 0, 1e7),
      memTotal: num(g.mem_total_mib, 1, 1e7),
      util: num(g.util_pct, 0, 100),
      temp: num(g.temp_c, 0, 150),
      power: num(g.power_w, 0, 2000)
    }
  }
  return r
}

// ---- state ----

function activeSlot(slots) {
  var sl = Array.isArray(slots) ? slots : []
  for (var i = 0; i < sl.length; i++) if (sl[i].processing) return sl[i]
  return null
}

// What a ready model is doing, from its slots, else its metrics. Without a /slots answer
// (--no-slots, API key, oversized) it says "ready", never "idle".
function workState(slots, metrics) {
  if (slots === null) {
    if (metrics && metrics.requests_processing !== null && metrics.requests_processing > 0) return "generating"
    return "ready"
  }
  var s = activeSlot(slots)
  if (s) return s.n_decoded !== null && s.n_decoded > 0 ? "generating" : "prefill"
  return "idle"
}

// One state name for a single-model server, from its answer and its systemd unit
function serverState(s) {
  if (!s) return "unknown"
  if (s.server === "ready") return s.role === "" ? "norole" : workState(s.slots, s.metrics)
  if (s.server === "loading") return "loading"
  if (s.server === "foreign") return "foreign"
  if (s.server === "timeout") return "timeout"
  if (s.server === "skipped") return "skipped"
  if (s.server === "off") {
    if (s.unitState === "active" || s.unitState === "activating") return "starting"
    if (s.unitState === "failed") return "failed"
    return "off"
  }
  return "error"
}

function modelState(m) {
  switch (m.status) {
  case "loaded": return workState(m.slots, m.metrics)
  case "unloaded": return m.failed ? "failed" : "unloaded"
  case "unknown": return "odd"
  default: return m.status   // loading, sleeping, downloading, incomplete
  }
}

// The role of a port: the one it reports now; for a port that does not report one, a transient
// unit is taken as a single server (serverProgram may start a router there, but no plan rests on
// that: plan() releases the GPU before any start, and restartBlocked() decides a transient
// restart like a router's), and a mapped service unit keeps the role seen this session, else is
// GUESSED to be a router. The guess is for display only: no plan decision rests on it (see roleKnown).
// hints: {"<port>": "router"|"single"} from updateRoles()
function roleFor(s, hints) {
  if (!s) return "single"
  if (s.server === "ready" && s.role) return s.role
  if (s.unitKind !== "service") return "single"
  var k = String(s.port)
  if (hints && has(hints, k) && (hints[k] === "router" || hints[k] === "single")) return hints[k]
  return "router"
}

// Is roleFor() known rather than guessed? Known: the port answers ready with a role now, its
// unit is transient (taken as single, see roleFor), or it answered with a role earlier in this
// session (a hint). (N-01)
function roleKnown(s, hints) {
  if (!s) return false
  if (s.server === "ready" && s.role) return true
  if (s.unitKind !== "service") return true
  var k = String(s.port)
  return !!(hints && has(hints, k) && (hints[k] === "router" || hints[k] === "single"))
}

// Why a ready router's model list cannot be trusted ("" when every entry is listed or counted as
// left out, nothing left out holds the GPU, and every status is known)
function routerListWhy(s) {
  if (s.modelsState !== "ok" || !Array.isArray(s.models)) return "its model list did not answer"
  var left = s.modelsOmitted || { count: 0, holding: 0, unknown: 0 }
  if (left.invalid || s.modelsTotal !== s.models.length + left.count) return "its model list is incomplete"
  if (left.holding > 0) return "a model it does not list holds the GPU"
  if (left.unknown > 0) return "a model has an unknown status"
  for (var i = 0; i < s.models.length; i++)
    if (s.models[i].status === "unknown") return "a model has an unknown status"
  return ""
}

// Why a port's GPU use is not known ("" when it is). Unknown never holds and is never treated
// as empty: plan() refuses every start or load while any port is unknown.
function unknownWhy(s, hints) {
  if (!s) return "has no status"
  switch (s.server) {
  case "timeout": return "did not answer within 2 s"
  case "skipped": return "was not asked in time"
  case "error": return "answered with an error"
  case "foreign": return "answers, but not as llama-server"
  }
  if (s.server === "ready") {
    if (s.role === "") return "answers, but did not say whether it is a router"
    return s.role === "router" ? routerListWhy(s) : ""
  }
  // a service port whose role was never seen and that is starting may be loading a model (N-01)
  if (!roleKnown(s, hints) && (s.server === "loading"
      || (s.server === "off" && RUNNING_UNIT.indexOf(s.unitState) >= 0)))
    return "is starting and has not said whether it is a router"
  if (s.server === "loading" && roleFor(s, hints) === "router") return "is a router that is still starting"
  if (s.server === "off" && (s.unitState === "unknown" || s.unitState === "deactivating"))
    return s.unitState === "unknown" ? "has a unit whose state could not be read" : "is still stopping"
  return ""
}

function unknownPorts(info, hints) {
  var out = []
  if (!info || info.error || !Array.isArray(info.servers)) return out
  for (var i = 0; i < info.servers.length; i++) {
    var why = unknownWhy(info.servers[i], hints)
    if (why) out.push({ port: info.servers[i].port, why: why })
  }
  return out
}

// Everything that can hold a model: each single-model server, and each model of a ready router.
// A port whose state is unknown is listed (for display) but never holds.
function instances(info, hints) {
  var out = []
  if (!info || info.error || !Array.isArray(info.servers)) return out
  for (var i = 0; i < info.servers.length; i++) {
    var s = info.servers[i]
    if (s.role === "router" && s.server === "ready") {
      var list = Array.isArray(s.models) ? s.models : []
      for (var j = 0; j < list.length; j++) {
        var m = list[j]
        out.push({
          key: s.port + "/" + m.id, port: s.port, kind: "router", model: m.id, name: m.id,
          state: modelState(m), holds: HOLD_MODEL.indexOf(m.status) >= 0,
          server: s, entry: m, slots: m.slots, metrics: m.metrics, props: m.props,
          metricsState: m.metricsState, slotsState: m.slotsState
        })
      }
    } else if (s.role !== "router") {
      var st = serverState(s)
      var name = s.props ? (s.props.alias || s.props.file) : ""
      var known = unknownWhy(s, hints) === ""
      out.push({
        key: String(s.port), port: s.port, kind: "single", model: name, name: name,
        state: st, holds: known && roleFor(s, hints) === "single" && HOLD_SINGLE.indexOf(st) >= 0,
        server: s, entry: null, slots: s.slots, metrics: s.metrics, props: s.props,
        metricsState: s.metricsState, slotsState: s.slotsState
      })
    }
  }
  return out
}

// Instances that hold (or are about to hold) GPU memory: a single server that is starting,
// loading or ready, a router model that is loaded, loading or sleeping
function holders(info, hints) {
  return instances(info, hints).filter(function(x) { return x.holds })
}

// Whether a model row offers "unload": a router model that holds the GPU, a sleeping one included
// (it reloads on its next request, so it is unloaded like a loaded one)
function canUnload(inst) {
  return !!inst && inst.kind === "router" && isObject(inst.entry) && HOLD_MODEL.indexOf(inst.entry.status) >= 0
}

// The GPU sample to show after an answer: only a full answer carries one, and any other answer
// (a bar poll, an error) clears it, so the panel never shows an old reading
function gpuAfter(v) {
  return isObject(v) && v.error === undefined && v.mode === "full" && v.gpu !== undefined ? v.gpu : null
}

// The plugin folder as a local path, from Qt.resolvedUrl("."): "" unless it is a file URL without
// a host whose decoded path has no control character. Qt encodes a "%" in a folder name as %25.
// The root and a path that starts with "//" (a host in disguise) are refused.
function localPath(url) {
  if (typeof url !== "string" || url.indexOf("file:///") !== 0) return ""
  var p
  try {
    p = decodeURIComponent(url.slice("file://".length))
  } catch (e) {
    return ""
  }
  if (p.replace(CONTROL, "") !== p || p.indexOf("//") === 0) return ""
  p = p.replace(/\/$/, "")
  return p.length > 1 ? p : ""
}

function serverOf(info, port) {
  if (!info || !Array.isArray(info.servers)) return null
  for (var i = 0; i < info.servers.length; i++) if (info.servers[i].port === port) return info.servers[i]
  return null
}

// Role seen per port in this session: the last role seen wins (a changed role drops the old
// hint), and ports that are no longer configured are dropped. A failed poll keeps the hints.
function updateRoles(hints, info) {
  var out = {}
  if (!info || info.error || !Array.isArray(info.servers)) {
    for (var k in hints) if (has(hints, k)) out[k] = hints[k]
    return out
  }
  for (var i = 0; i < info.servers.length; i++) {
    var s = info.servers[i]
    var key = String(s.port)
    if (s.server === "ready" && s.role) out[key] = s.role
    else if (hints && has(hints, key)) out[key] = hints[key]
  }
  return out
}

// ---- swap guard ----

// The steps for a start or load the user asked for. When another model holds the GPU the
// answer is an explicit switch: release every holder first (unload a router model, stop a single
// server's unit), then the target. Never more than what was asked: a server this widget cannot
// stop blocks the switch instead of being worked around. Fails closed: while any configured
// port's state is not fully known (unknownWhy), nothing is planned.
// target: {action: "start"|"load", port, model (load only), name (optional label)}
// hints: {"<port>": "router"|"single"} from updateRoles()
// -> {steps: [{action, port, model}], switching, blocked: "" | reason, label}
//    (no steps and no reason: the target already holds the GPU; label says so)
function plan(info, target, hints) {
  function none(why) { return { steps: [], switching: false, blocked: why, label: "", frees: [] } }
  if (!info || info.error || !Array.isArray(info.servers)) return none("no status yet")
  if (!isObject(target) || (target.action !== "start" && target.action !== "load")) return none("invalid target")
  var srv = serverOf(info, target.port)
  if (!srv) return none("invalid target")
  var model = ""
  if (target.action === "load") {
    model = ident(target.model)
    if (!model || srv.role !== "router") return none("invalid target")
  }
  var key = target.action === "load" ? srv.port + "/" + model : String(srv.port)
  var last = { action: target.action, port: srv.port, model: model }
  var name = model || ident(target.name) || "port " + srv.port
  var hs = holders(info, hints)
  // Already there (a sleeping target is not: loading wakes it, so the others go first)
  for (var i = 0; i < hs.length; i++) {
    if (hs[i].key === key && !(hs[i].entry && hs[i].entry.status === "sleeping"))
      return { steps: [], switching: false, blocked: "", frees: [],
               label: name + (target.action === "load" ? " is already loaded" : " is already running") }
  }
  var unknown = unknownPorts(info, hints)
  if (unknown.length > 0)
    return none("Port " + unknown[0].port + " " + unknown[0].why
      + ", so what holds the GPU is not known. Nothing was changed; try again in a moment.")
  var unseen = unwatchedWhy(info)
  if (unseen) return none(unseen)

  // A port whose role is only guessed (N-01): a plain start while nothing holds the GPU is safe
  // whichever role it has; while anything holds, refuse rather than guess.
  if (target.action === "start" && !roleKnown(srv, hints)) {
    if (hs.length === 0) return { steps: [last], switching: false, blocked: "", label: "start " + name, frees: [] }
    var h0 = hs[0]
    return none("Port " + srv.port + " has not answered in this session, so it is not known whether"
      + " starting it loads a model. " + (h0.kind === "router" ? "Unload " : "Stop ")
      + (h0.name || "the server") + " on port " + h0.port
      + " first, or start it while nothing is loaded. Nothing was changed.")
  }

  // Every start may load a model: a single server loads its own, and a router loads the models its
  // preset marks load-on-startup (llama.cpp b12977, server_models::load_startup_models), which the
  // widget cannot see before the start. So a start, of a router too, releases the holders first.
  var steps = []
  var frees = []   // what the release steps take off the GPU, for the chip's label
  for (var h = 0; h < hs.length; h++) {
    var x = hs[h]
    if (x.key === key) continue   // the sleeping target itself
    frees.push(x.name || "port " + x.port)
    if (x.kind === "router") {
      steps.push({ action: "unload", port: x.port, model: x.model })
    } else if (RUNNING_UNIT.indexOf(x.server.unitState) >= 0) {
      steps.push({ action: "stop", port: x.port, model: "" })
    } else if (x.server.unitState === "unknown") {
      return none("The state of " + x.server.unit + ".service (port " + x.port
        + ") could not be read. Nothing was changed; try again in a moment.")
    } else {
      return none("Stop " + (x.name || "the server") + " on port " + x.port
        + " first: this widget did not start it, so it cannot stop it.")
    }
  }
  steps.push(last)
  var switching = steps.length > 1
  return {
    steps: steps,
    switching: switching,
    blocked: "",
    frees: frees,
    label: switching ? "switch to " + name : (target.action === "load" ? "load " : "start ") + name
  }
}

// The infoAt of a status, for startSwap() and restartBlocked(): when its poll started, or 0 (no
// status yet) when the poll asked for other ports or units than the settings name now. Its units
// are then not the ones a command would act on.
function statusAt(startedAt, askedFor, asking) {
  return askedFor === asking ? startedAt : 0
}

// Why "restart" on a port is refused ("" when it may run). A single server's restart reloads only
// the model it already holds. A router's restart may load the models its preset marks
// load-on-startup (see plan()), so it waits until nothing on another port holds the GPU and every
// other port's state is known. Its own models go down with it, so they do not count. Given `now`,
// no restart is decided without a status for the current settings (infoAt 0, see statusAt), and
// a router's restart is decided on a fresh status only, as startSwap() decides a start. A
// transient unit's restart is decided the same way: it runs the current serverProgram, which may
// not be the program that started the server, so it may load another model or start a router.
function restartBlocked(info, port, hints, now, infoAt, maxAgeMs) {
  if (!info || info.error || !Array.isArray(info.servers)) return "no status yet"
  var srv = serverOf(info, port)
  if (!srv) return "invalid target"
  var transient = srv.unitKind !== "service"
  var seen = now === undefined || infoAt > 0
  if (seen && !transient && roleFor(srv, hints) !== "router") return ""
  if (now !== undefined && (typeof infoAt !== "number" || !(infoAt > 0) || now - infoAt > maxAgeMs))
    return "The status is not fresh; checking again. Click once more in a moment."
  var unknown = unknownPorts(info, hints).filter(function(u) { return u.port !== srv.port })
  if (unknown.length > 0)
    return "Port " + unknown[0].port + " " + unknown[0].why
      + ", so what holds the GPU is not known. Nothing was changed; try again in a moment."
  var unseen = unwatchedWhy(info)
  if (unseen) return unseen
  var hs = holders(info, hints).filter(function(x) { return x.port !== srv.port })
  if (hs.length === 0) return ""
  var h0 = hs[0]
  return (h0.kind === "router" ? "Unload " : "Stop ") + (h0.name || "the server") + " on port " + h0.port
    + (transient
      ? " first: restarting port " + srv.port + " runs the current serverProgram, which may load another model."
      : " first: restarting the router on port " + srv.port + " may load its startup models.")
    + " Nothing was changed."
}

// Has a release step taken effect in this poll? Only what the poll shows counts: a port or a
// model missing from the answer, an incomplete model list or an unreadable unit is "not yet".
function stepDone(info, step) {
  if (!info || info.error || !isObject(step)) return false
  if (step.action === "check") return true   // its command exited 0; the next step is planned again on this poll
  var srv = serverOf(info, step.port)
  if (!srv) return false
  if (step.action === "unload") {
    // the whole router is down (its unit settled): its models are gone too
    if (srv.server === "off") return SETTLED_UNIT.indexOf(srv.unitState) >= 0
    if (srv.server !== "ready" || srv.role !== "router" || routerListWhy(srv) !== "") return false
    for (var i = 0; i < srv.models.length; i++) {
      var m = srv.models[i]
      if (m.id === step.model) return HOLD_MODEL.indexOf(m.status) < 0
    }
    return false
  }
  if (step.action === "stop") {
    var st = serverState(srv)
    return (st === "off" || st === "failed") && SETTLED_UNIT.indexOf(srv.unitState) >= 0
  }
  return false
}

// swap: {steps, index, phase: "run"|"wait", since (ms), failed: "", ran, label}
// -> "idle" (nothing to do), "busy" (a step's command runs), "wait", "advance" (run the next
//    step), "fail" (the command did not report back, or the release did not show, within timeoutMs)
function swapNext(swap, info, now, timeoutMs) {
  if (!isObject(swap) || swap.failed) return "idle"
  if (swap.phase === "run") return now - swap.since > timeoutMs ? "fail" : "busy"
  if (swap.phase !== "wait" || !Array.isArray(swap.steps)) return "idle"
  var step = swap.steps[swap.index]
  if (!step) return "idle"
  if (stepDone(info, step)) return "advance"
  if (now - swap.since > timeoutMs) return "fail"
  return "wait"
}

function stepLabel(step) {
  if (!isObject(step)) return ""
  if (step.action === "unload") return "unload " + step.model + " on " + step.port
  if (step.action === "stop") return "stop the server on " + step.port
  if (step.action === "load") return "load " + step.model + " on " + step.port
  if (step.action === "start") return "start the server on " + step.port
  if (step.action === "check") return "check the server program for port " + step.port
  return ""
}

// ---- swap wiring (BarWidget.qml keeps only the glue: run the step, poll, flash) ----

function withSwap(swap, changes) {
  var s = {}
  for (var k in swap) if (has(swap, k)) s[k] = swap[k]
  for (var c in changes) if (has(changes, c)) s[c] = changes[c]
  return s
}

// A click on start or load. The plan is made only on a status younger than maxAgeMs (two poll
// intervals); an older one asks for a fresh poll first.
// -> {swap: new swap | null, run: first step | null, flash: text for the panel, poll: bool}
function startSwap(info, target, hints, now, infoAt, maxAgeMs) {
  var out = { swap: null, run: null, flash: "", poll: false }
  if (typeof infoAt !== "number" || !(infoAt > 0) || now - infoAt > maxAgeMs) {
    out.flash = "The status is not fresh; checking again. Click once more in a moment."
    out.poll = true
    return out
  }
  var p = plan(info, target, hints)
  if (p.blocked) {
    out.flash = p.blocked
    return out
  }
  if (p.steps.length === 0) {
    out.flash = p.label
    return out
  }
  // A switch that ends in a transient start first runs the start's program checks alone
  // (llama-ctl.sh check), so a program that would fail stops the switch before anything is released
  var steps = p.steps
  var last = steps[steps.length - 1]
  var dest = serverOf(info, last.port)
  if (p.switching && last.action === "start" && dest && dest.unitKind !== "service")
    steps = [{ action: "check", port: last.port, model: "" }].concat(steps)
  out.swap = { steps: steps, index: 0, phase: "run", since: now, failed: "", ran: 0, label: p.label,
               target: { action: target.action, port: target.port, model: target.model, name: target.name } }
  out.run = steps[0]
  return out
}

// A step's command exited. Only a normal exit (exitStatus 0) with exit code 0 counts as done;
// the last step done ends the switch.
// -> {swap, flash}
function stepExit(swap, exitCode, exitStatus, now) {
  if (!isObject(swap) || swap.failed || swap.phase !== "run" || !Array.isArray(swap.steps))
    return { swap: swap, flash: "" }
  var step = swap.steps[swap.index]
  if (exitStatus !== 0 || exitCode !== 0)
    return { swap: withSwap(swap, { failed: "could not " + stepLabel(step) }), flash: "" }
  if (swap.index >= swap.steps.length - 1) return { swap: null, flash: swap.label || stepLabel(step) }
  return { swap: withSwap(swap, { phase: "wait", since: now, ran: swap.index + 1 }), flash: "" }
}

// A blocked reason without its "Nothing was changed" sentence, for a switch that reports what ran
function withoutNothingChanged(why) {
  return String(why).replace(/ Nothing was changed\.$/, "").replace(/ Nothing was changed; try/, " Try")
}

// The same releases, in any order, before the same last step. The order of the releases follows the
// ports and each router's model list, and which goes first does not matter
function sameSteps(a, b) {
  function key(steps) {
    var k = steps.map(function(s) { return JSON.stringify([s.action, s.port, s.model]) })
    return JSON.stringify([k.slice(0, -1).sort(), k.slice(-1)])
  }
  return key(a) === key(b)
}

// After each poll. After the program check, and before the LAST step, the plan is made again on
// this poll: if another model took the GPU meanwhile, or a port's state is unknown, the switch
// fails and nothing more runs.
// -> {swap, run: step to run | null, flash}
function swapTick(swap, info, hints, now, timeoutMs) {
  var out = { swap: swap, run: null, flash: "" }
  if (!isObject(swap) || swap.failed || !Array.isArray(swap.steps)) return out
  var next = swapNext(swap, info, now, timeoutMs)
  var step = swap.steps[swap.index]
  if (next === "fail") {
    out.swap = withSwap(swap, { failed: swap.phase === "run"
      ? "the command to " + stepLabel(step) + " did not report back"
      : step.action === "check" ? "timed out waiting for a status after the program check"
      : "timed out waiting to " + stepLabel(step) })
    return out
  }
  if (next !== "advance") return out
  var i = swap.index + 1
  var s = swap.steps[i]
  var again
  // The check ran on its own: before anything is released, the plan is made again on this poll
  // and must still give the same steps (sameSteps)
  if (step.action === "check") {
    again = plan(info, swap.target, hints)
    if (!again.blocked && again.steps.length === 0) {
      out.swap = null
      out.flash = again.label
      return out
    }
    if (again.blocked || !sameSteps(again.steps, swap.steps.slice(i))) {
      // failureText says "Nothing else was changed", so the reason does not say it too
      out.swap = withSwap(swap, { failed: again.blocked
        ? "stopped before anything was released: " + withoutNothingChanged(again.blocked)
        : "the status changed after the check, so nothing was released" })
      return out
    }
  }
  if (i === swap.steps.length - 1) {
    again = plan(info, { action: s.action, port: s.port, model: s.model }, hints)
    if (!again.blocked && again.steps.length === 0) {
      out.swap = null
      out.flash = again.label
      return out
    }
    if (again.blocked || again.steps.length !== 1) {
      // the release steps already ran, so the reason's "Nothing was changed" no longer holds
      out.swap = withSwap(swap, { failed: again.blocked
        ? "stopped before the last step: " + withoutNothingChanged(again.blocked)
        : "another model took the GPU before the last step" })
      return out
    }
  }
  out.swap = withSwap(swap, { index: i, phase: "run", since: now })
  out.run = s
  return out
}

// The panel's text for a failed switch: what failed, and which commands already ran
function failureText(swap) {
  if (!isObject(swap) || !swap.failed) return ""
  var ran = typeof swap.ran === "number" && swap.ran > 0 && Array.isArray(swap.steps) ? swap.steps.slice(0, swap.ran) : []
  ran = ran.filter(function(s) { return s.action !== "check" })   // a check changes nothing
  return "Switch failed: " + String(swap.failed).replace(/\.$/, "") + "."
    + (ran.length ? " Already done: " + ran.map(stepLabel).join(", ") + "." : " Nothing else was changed.")
}

// A chip's click runs only if the row still shows what was pressed: a poll can reorder the rows
// (same count, so the delegates stay) between the press and the release
function sameTarget(pressedKey, key) {
  return typeof pressedKey === "string" && pressedKey === key
}

// The panel's note for a server on a transient port that the widget did not start
function outsideNote(s) {
  var owner = isObject(s) && s.ownerSeen && typeof s.owner === "string" ? s.owner : ""
  if (/^milos-llama-server-[0-9]{1,5}$/.test(owner))
    return "Started by Motri 2.x: stop it with systemctl --user stop " + owner + ".service, then start it here."
  var own = /^motri-llama-server-([0-9]{1,5})$/.exec(owner)
  if (own)
    return "Started by the widget's unit for port " + own[1] + ": stop it with systemctl --user stop " + owner
      + ".service."
  if (UNIT_NAME.test(owner))
    return "Started by " + owner + ".service: map it in the units setting (" + s.port + "=" + owner
      + ") to control it here."
  return "Started outside the widget: stop it where it was started."
}

// The label of a start or load chip, from the same plan the click runs. It always starts with
// the verb, so the chip that loads a model is findable; a switch also names what it replaces.
function chipLabel(p, verb) {
  if (!isObject(p) || !p.switching) return verb
  var names = []
  if (Array.isArray(p.frees))
    for (var i = 0; i < p.frees.length && names.length < 2; i++) {
      var n = plain(p.frees[i], 24)
      if (n) names.push(n)
    }
  return verb + " · " + (names.length ? "replaces " + names.join(" + ") : "switch")
}

// A minimal environment for the helper processes (S-09): only ENV_KEEP from the shell's own
// environment, so BASH_ENV, ENV, LD_PRELOAD and the like never reach bash.
// get: name -> value (Quickshell.env)
function helperEnv(get) {
  var env = {}
  for (var i = 0; i < ENV_KEEP.length; i++) {
    var v = get(ENV_KEEP[i])
    if (typeof v === "string" && v !== "" && v.length <= 4096 && v.indexOf("\u0000") < 0) env[ENV_KEEP[i]] = v
  }
  var path = get("PATH")
  env.PATH = typeof path === "string" && path !== "" && path.length <= 4096 ? path : "/usr/bin"
  return env
}

// ---- live speed per instance ----

// samples: {key: {task, decoded, t}}, rates: {key: tokens/s}; returns new objects
function updateRates(samples, rates, info, now) {
  var ns = {}
  var nr = {}
  var ins = instances(info)
  for (var i = 0; i < ins.length; i++) {
    var x = ins[i]
    if (x.state !== "generating") continue
    var s = activeSlot(x.slots)
    if (!s || s.n_decoded === null || s.n_decoded <= 0) continue
    var last = samples && has(samples, x.key) ? samples[x.key] : null
    var prev = rates && has(rates, x.key) ? rates[x.key] : 0
    if (last && last.task === s.task && s.n_decoded >= last.decoded && now > last.t) {
      var rate = (s.n_decoded - last.decoded) / ((now - last.t) / 1000)
      nr[x.key] = prev > 0 ? 0.5 * prev + 0.5 * rate : rate
    } else if (prev > 0) {
      nr[x.key] = prev
    }
    ns[x.key] = { task: s.task, decoded: s.n_decoded, t: now }
  }
  return { samples: ns, rates: nr }
}

// ---- what the bar says ----

function shortName(id) {
  var s = typeof id === "string" ? id : ""
  var slash = s.lastIndexOf("/")
  return (slash >= 0 ? s.slice(slash + 1) : s).slice(0, 16)
}

// Bar label after the icon, by priority: a generating model (name + live t/s) > a switch in
// progress > prompt/loading/starting > the loaded model's name > nothing (icon only).
// active (urgent color) when two models hold the GPU at once or a switch failed.
function summary(info, rates, swap, hints) {
  if (!info) return { text: "", active: false }
  if (info.error) return { text: "?", active: false }
  var ins = instances(info, hints)
  var hs = ins.filter(function(x) { return x.holds })
  var warn = hs.length > 1
  var i
  for (i = 0; i < ins.length; i++) {
    if (ins[i].state === "generating") {
      var r = rates && has(rates, ins[i].key) ? rates[ins[i].key] : 0
      var nm = shortName(ins[i].name)
      return { text: (nm ? nm + " " : "") + (r > 0 ? fmtRate(r) + " t/s" : "gen"), active: warn }
    }
  }
  if (isObject(swap) && swap.failed) return { text: "switch failed", active: true }
  if (isObject(swap) && (swap.phase === "run" || swap.phase === "wait")) return { text: "switching", active: warn }
  var busyWords = { prefill: "prompt", loading: "loading", starting: "starting" }
  var order = ["prefill", "loading", "starting"]
  for (var o = 0; o < order.length; o++) {
    for (i = 0; i < ins.length; i++) {
      if (ins[i].state === order[o]) {
        var n = shortName(ins[i].name)
        return { text: (n ? n + " " : "") + busyWords[order[o]], active: warn }
      }
    }
  }
  for (i = 0; i < hs.length; i++) {
    return { text: (shortName(hs[i].name) || "ready") + (warn ? " +" + (hs.length - 1) : ""), active: warn }
  }
  for (i = 0; i < ins.length; i++) {
    if (ins[i].kind === "single" && ins[i].state === "failed") return { text: "failed", active: false }
    if (ins[i].kind === "single" && ins[i].state === "foreign") return { text: "?", active: false }
  }
  // a port whose state is not known: never "nothing loaded"
  if (unknownPorts(info, hints).length > 0) return { text: "?", active: false }
  return { text: "", active: false }
}

// The panel's GPU line: who holds it, and whether that is known
function gpuLine(info, hints) {
  if (!info) return "checking…"
  if (info.error) return info.error
  var hs = holders(info, hints)
  var unknown = unknownPorts(info, hints)
  var n = hs.length
  var line = n === 0 ? "no model in GPU memory"
    : n === 1 ? (hs[0].name || "a model") + " holds the GPU"
    : n + " models hold the GPU"
  if (unknown.length === 0) return line
  return (n === 0 ? "GPU use unknown" : line) + ": port " + unknown[0].port + " " + unknown[0].why
}

// One tooltip line per server, then warnings and the click hints (QML passes each through plain())
function tooltipLines(info, rates, swap, hints) {
  var lines = ["llama.cpp"]
  if (!info) {
    lines.push("checking…")
  } else if (info.error) {
    lines.push(info.error)
  } else {
    var ins = instances(info, hints)
    for (var i = 0; i < info.servers.length; i++) {
      var s = info.servers[i]
      var listWhy = s.role === "router" && s.server === "ready" ? routerListWhy(s) : ""
      if (listWhy) {
        lines.push(s.port + " router · state unknown: " + listWhy)
      } else if (s.role === "router" && s.server === "ready") {
        var parts = []
        for (var j = 0; j < ins.length; j++) {
          var x = ins[j]
          if (x.port !== s.port || ["unloaded", "downloading", "incomplete", "odd"].indexOf(x.state) >= 0) continue
          if (parts.length < 3) parts.push(shortName(x.name) + " " + stateLabel(x.state) + rateText(rates, x))
        }
        lines.push(s.port + " router · " + (parts.length ? parts.join(", ") : "no model loaded"))
      } else {
        for (var k = 0; k < ins.length; k++) {
          var y = ins[k]
          if (y.port !== s.port) continue
          lines.push(s.port + " · " + (y.name ? shortName(y.name) + " · " : "") + stateLabel(y.state) + rateText(rates, y))
        }
        if (s.role === "router") lines.push(s.port + " router · " + stateLabel(serverState(s)))
      }
    }
    var hs = ins.filter(function(z) { return z.holds })
    if (hs.length > 1) lines.push("warning: " + hs.length + " models hold the GPU at once")
  }
  if (isObject(swap) && Array.isArray(swap.steps)) {
    lines.push(swap.failed ? failureText(swap)
      : "switching: " + stepLabel(swap.steps[swap.index]) + " (" + (swap.index + 1) + "/" + swap.steps.length + ")")
  }
  lines.push("Left: panel · Middle: web UI · Right: refresh")
  return lines
}

function rateText(rates, x) {
  var r = rates && has(rates, x.key) ? rates[x.key] : 0
  return x.state === "generating" && r > 0 ? " " + fmtRate(r) + " t/s" : ""
}

// Which instance the panel's snippets follow: the one asked for if it still exists, else a
// generating one, else the first that holds the GPU, else the first server
function pickSelection(info, wanted) {
  var ins = instances(info)
  var i
  for (i = 0; i < ins.length; i++) if (ins[i].key === wanted) return wanted
  for (i = 0; i < ins.length; i++) if (ins[i].state === "generating") return ins[i].key
  for (i = 0; i < ins.length; i++) if (ins[i].holds) return ins[i].key
  return ins.length ? ins[0].key : ""
}

var STATE_LABEL = {
  unknown: "checking…",
  error: "error",
  ready: "ready",
  foreign: "port answers, but not as llama-server",
  idle: "idle",
  generating: "generating",
  prefill: "reading prompt",
  timeout: "no answer within 2 s (state unknown)",
  skipped: "not asked this poll (state unknown)",
  norole: "answers, role unknown",
  loading: "loading model",
  starting: "starting",
  failed: "failed",
  off: "not running",
  unloaded: "not loaded",
  sleeping: "sleeping",
  downloading: "downloading",
  incomplete: "download incomplete",
  odd: "unknown status"
}

function stateLabel(s) {
  return has(STATE_LABEL, s) ? STATE_LABEL[s] : String(s)
}

function fmtInt(n) {
  if (typeof n !== "number" || !isFinite(n)) return "–"
  return String(Math.round(n)).replace(/\B(?=(\d{3})+(?!\d))/g, ",")
}

function fmtRate(x) {
  if (typeof x !== "number" || !isFinite(x) || x <= 0) return "–"
  return x < 10 ? x.toFixed(1) : String(Math.round(x))
}

function gib(mib) {
  return typeof mib === "number" && isFinite(mib) ? (mib / 1024).toFixed(1) : "–"
}

// Copy-ready snippets. Inputs are a base URL built from a validated integer port and a model id
// that passed ident(); nothing else is interpolated.
function snippets(baseUrl, model) {
  var m = ident(model) || "local"
  var v1 = baseUrl + "/v1"
  return {
    url: v1,
    openaiEnv: "export OPENAI_BASE_URL=" + v1 + "\n"
      + "export OPENAI_API_KEY=local\n"
      + "export OPENAI_MODEL=" + m + "\n",
    anthropicEnv: "export ANTHROPIC_BASE_URL=" + baseUrl + "\n"
      + "export ANTHROPIC_AUTH_TOKEN=local\n"
      + "export ANTHROPIC_MODEL=" + m + "\n",
    curl: "curl " + v1 + "/chat/completions \\\n"
      + "  -H 'Content-Type: application/json' \\\n"
      + "  -d '{\"model\": \"" + m + "\", \"messages\": [{\"role\": \"user\", \"content\": \"Hello\"}]}'\n",
    typescript: "import OpenAI from \"openai\";\n\n"
      + "const client = new OpenAI({ baseURL: \"" + v1 + "\", apiKey: \"local\" });\n\n"
      + "const res = await client.chat.completions.create({\n"
      + "  model: \"" + m + "\",\n"
      + "  messages: [{ role: \"user\", content: \"Hello\" }],\n"
      + "});\n"
      + "console.log(res.choices[0].message.content);\n"
  }
}

// ---- demo states for `omarchy agent look plugin <dir> --set demo=<name>` ----
// Raw helper answers that go through validate() like real ones. In demo mode the widget starts
// no process and its buttons do nothing.

function demoSingle(state, extra) {
  var s = {
    port: 8080, server: "off", role: null, build: null, unit: TRANSIENT_PREFIX + "8080", unitKind: "transient",
    unitState: "inactive", owner: null, ownerSeen: false, metricsState: "unavailable", slotsState: "unavailable",
    metrics: null, slots: null, props: null, modelsState: "unavailable", modelsTotal: null, models: null
  }
  if (state !== "off") {
    s.server = "ready"; s.role = "single"; s.build = "b12977-1579b0254"; s.unitState = "active"
    s.owner = TRANSIENT_PREFIX + "8080"; s.ownerSeen = true; s.metricsState = "ok"; s.slotsState = "ok"
    s.metrics = { prompt_tokens_total: 18234, prompt_tokens_seconds: 912.4, tokens_predicted_total: 5310,
                  predicted_tokens_seconds: 38.2, requests_processing: state === "gen" ? 1 : 0,
                  requests_deferred: 0, n_tokens_max: 9120 }
    s.slots = [{ id: 0, task: state === "gen" ? 41 : -1, n_ctx: 65536, processing: state === "gen",
                 n_decoded: state === "gen" ? 412 : null, n_remain: state === "gen" ? 600 : null }]
    s.props = { alias: "qwen4", file: "Qwen4-35B-A3B-Q4_K_M.gguf", n_ctx: 65536, total_slots: 1,
                build: "b12977-1579b0254", sleeping: false, vision: true, audio: false,
                reasoning: ["low", "high", "xhigh"] }
  }
  for (var k in extra) if (has(extra, k)) s[k] = extra[k]
  return s
}

function demoRouter(status, extra) {
  var loaded = status === "loaded"
  var m = { id: "inkling-mini", status: status, failed: false, exitCode: null,
            metricsState: loaded ? "ok" : "unavailable", slotsState: loaded ? "ok" : "unavailable",
            metrics: loaded ? { prompt_tokens_total: 2210, prompt_tokens_seconds: 281.5, tokens_predicted_total: 840,
                                predicted_tokens_seconds: 15.8, requests_processing: 0, requests_deferred: 0,
                                n_tokens_max: 3100 } : null,
            slots: loaded ? [{ id: 0, task: -1, n_ctx: 65536, processing: false, n_decoded: null, n_remain: null }] : null,
            props: loaded ? { alias: "inkling-mini", file: "Inkling-2-Mini-UD-Q4_K_M.gguf", n_ctx: 65536,
                              total_slots: 1, build: "b12977-1579b0254", sleeping: false, vision: false,
                              audio: false, reasoning: [] } : null }
  var s = {
    port: 9931, server: "ready", role: "router", build: "b12977-1579b0254", unit: "llama", unitKind: "service",
    unitState: "active", owner: "llama", ownerSeen: true, metricsState: "unavailable", slotsState: "unavailable",
    metrics: null, slots: null, props: null, modelsState: "ok", modelsTotal: 1, models: [m]
  }
  for (var k in extra) if (has(extra, k)) s[k] = extra[k]
  return s
}

function demo(name) {
  var gpu = { name: "NVIDIA GeForce RTX 3060", mem_used_mib: 788, mem_total_mib: 12288, util_pct: 0,
              temp_c: 41, power_w: 10 }
  function withGpu(used, util) {
    return { name: gpu.name, mem_used_mib: used, mem_total_mib: 12288, util_pct: util, temp_c: 48, power_w: 60 }
  }
  function answer(servers, g) { return { v: 3, mode: "full", servers: servers, gpu: g } }
  var routerOff = demoRouter("unloaded", { server: "off", role: null, build: null, unitState: "inactive",
                                           owner: null, ownerSeen: false, modelsState: "unavailable", models: null })
  var d = {
    "off": { raw: answer([demoSingle("off"), routerOff], gpu), rates: {}, swap: null },
    "qwen4-idle": { raw: answer([demoSingle("idle"), demoRouter("unloaded")], withGpu(8410, 0)), rates: {}, swap: null },
    "qwen4-generating": { raw: answer([demoSingle("gen"), demoRouter("unloaded")], withGpu(8530, 96)),
                          rates: { "8080": 38.6 }, swap: null },
    "inkling-loading": { raw: answer([demoSingle("off"), demoRouter("loading")], withGpu(5120, 40)), rates: {}, swap: null },
    "inkling-idle": { raw: answer([demoSingle("off"), demoRouter("loaded")], withGpu(10650, 0)), rates: {}, swap: null },
    "switching": { raw: answer([demoSingle("idle", { unitState: "deactivating" }), demoRouter("unloaded")], withGpu(8410, 0)),
                   rates: {}, swap: { steps: [{ action: "stop", port: 8080, model: "" },
                                             { action: "load", port: 9931, model: "inkling-mini" }],
                                      index: 0, phase: "wait", since: 0, failed: "", label: "switch to inkling-mini" } },
    "two-models": { raw: answer([demoSingle("idle"), demoRouter("loaded")], withGpu(12100, 0)), rates: {}, swap: null },
    "helper-error": { raw: { error: "helper output too large" }, rates: {}, swap: null },
    // 9931 was not asked (time budget): unknown, not "nothing loaded"
    "unknown-port": { raw: answer([demoSingle("off"), demoRouter("unloaded", { server: "skipped", role: null, build: null,
                                   owner: null, ownerSeen: false, modelsState: "unavailable", modelsTotal: null,
                                   models: null })], withGpu(5200, 0)), rates: {}, swap: null },
    // the router's model list did not answer: a start of qwen4 is refused (the flash shows why)
    "plan-blocked": { raw: answer([demoSingle("off"), demoRouter("loaded", { modelsState: "unavailable",
                                   modelsTotal: null, models: [] })], withGpu(10650, 0)), rates: {}, swap: null },
    // qwen4 was stopped, then the load failed
    "switch-failed": { raw: answer([demoSingle("off"), demoRouter("unloaded")], gpu), rates: {},
                       swap: { steps: [{ action: "stop", port: 8080, model: "" },
                                       { action: "load", port: 9931, model: "inkling-mini" }],
                               index: 1, phase: "run", since: 0, failed: "could not load inkling-mini on 9931", ran: 1,
                               label: "switch to inkling-mini" } }
  }
  if (typeof name !== "string" || !has(d, name)) return null
  var out = d[name]
  out.flash = name === "plan-blocked"
    ? plan(validate(out.raw), { action: "start", port: 8080 }, {}).blocked : ""
  return out
}

// The widget state for a demo name: "" (demo cleared) is the state before the first poll, so no
// fixture stays on screen; an unknown name shows the helper-error look. Neither keeps the
// selected model or the age of the last full answer.
function demoState(name) {
  if (name === "")
    return { info: null, gpu: null, rates: {}, samples: {}, roles: {}, swap: null, flash: "", updatedAt: "",
             selected: "", infoAt: 0 }
  var d = demo(name) || demo("helper-error")
  var info = validate(d.raw)
  return { info: info, gpu: gpuAfter(info), rates: d.rates, samples: {}, roles: {}, swap: d.swap,
           flash: plain(d.flash || "", 160), updatedAt: "12:00:00", selected: "", infoAt: 0 }
}
