import QtQuick
import QtTest
import "../Model.js" as Model

// Unit tests for Model.js in the real QML engine (the widget's own JS runtime).
// Run: QT_QPA_PLATFORM=offscreen /usr/lib/qt6/bin/qmltestrunner -input tests/tst_model.qml
TestCase {
  name: "Model"

  // A helper answer with the given servers (raw, as llama-info.sh prints it)
  function raw(servers, gpu) {
    return { v: 3, mode: "full", servers: servers, gpu: gpu === undefined ? null : gpu }
  }

  function single(port, extra) {
    var s = { port: port, server: "ready", role: "single", unit: "motri-llama-server-" + port,
              unitKind: "transient", unitState: "active", owner: "motri-llama-server-" + port, ownerSeen: true,
              metricsState: "ok", slotsState: "ok", metrics: null,
              slots: [{ id: 0, task: -1, processing: false, n_decoded: null }],
              props: { alias: "qwen4", n_ctx: 65536, reasoning: [] } }
    for (var k in extra) s[k] = extra[k]
    return s
  }

  function router(port, models, extra) {
    var s = { port: port, server: "ready", role: "router", build: "b12977-1579b0254", unit: "llama",
              unitKind: "service", unitState: "active", owner: "llama", ownerSeen: true,
              modelsState: "ok", modelsTotal: models.length, models: models }
    for (var k in extra) s[k] = extra[k]
    return s
  }

  function m(id, status, extra) {
    var o = { id: id, status: status, failed: false, exitCode: null }
    for (var k in extra) o[k] = extra[k]
    return o
  }

  // ---- plain(): the guard for host-rendered sinks (button text, tooltip) ----
  function test_plain_strips_markup_and_controls() {
    var out = Model.plain('<img src="http://127.0.0.1:9/x.png"> & <b>bold</b>', 200)
    verify(!/[<>&]/.test(out), "markup characters removed: " + out)
    compare(Model.plain("a\u0000b\u001bc\u007fd‮e⁦f​g", 50), "abcdefg")
    // S-08: line/paragraph separators, ALM, BOM, soft hyphen, invisible operators
    compare(Model.plain("a\u2028b\u2029c\u061cd\ufeffe\u00adf\u2060g\u2064h", 50), "abcdefgh")
  }

  function test_plain_caps_length() {
    compare(Model.plain("x".repeat(500), 40).length, 40)
    compare(Model.plain("", 10), "")
  }

  function test_plain_accepts_non_strings() {
    compare(Model.plain(12345, 10), "12345")
    compare(Model.plain(null, 10), "null")
  }

  // ---- settings parsers ----
  function test_parse_ports() {
    compare(Model.parsePorts("8080,9931").ports, [8080, 9931])
    compare(Model.parsePorts(" 8080 , 9931 ").ports, [8080, 9931])
    compare(Model.parsePorts("8080,8080,9931").ports, [8080, 9931])
    compare(Model.parsePorts(8080).ports, [8080])
    compare(Model.parsePorts("1,2,3,4").ports, [1, 2, 3, 4])
    compare(Model.parsePorts("1,2,2,3,4").ports, [1, 2, 3, 4])
    var bad = ["", "0", "65536", "8080,", ",8080", "8080,,9931", "1,2,3,4,5", "8080;id", "1e3", "-1",
               "8080 9931", "0x50", "08080x", null, undefined, {}, [8080], "１２３"]
    for (var i = 0; i < bad.length; i++) {
      var r = Model.parsePorts(bad[i])
      compare(r.error, "invalid ports", "refused: " + String(bad[i]))
      compare(r.ports.length, 0)
    }
    compare(Model.parsePorts("8080,9931").error, "")
    compare(Model.parsePorts("x".repeat(200)).error, "invalid ports")
  }

  function test_parse_units() {
    var r = Model.parseUnits("9931=llama")
    compare(r.error, "")
    compare(r.map["9931"], "llama")
    compare(Model.parseUnits("").error, "")
    compare(Object.keys(Model.parseUnits("").map).length, 0)
    compare(Model.parseUnits(" 9931 = llama , 8081=llama_server-2 ").map["8081"], "llama_server-2")
    compare(Model.parseUnits("9931=llama" + "x".repeat(59)).error, "")
    // S-05: only names that start with "llama" (the helpers refuse any other user service)
    var bad = ["9931=llama;id", "9931=../x", "9931=a.b", "x=llama", "9931=", "9931=llama,9931=other",
               "70000=llama", "9931=-x", "9931=llama,", "9931=a@b", "9931=" + "x".repeat(65), "9931",
               "9931=llama\n8080=x", "9931=lla ma", null, 42, "9931=pipewire", "8081=my_server-2",
               "9931=llama" + "x".repeat(60), "9931=Llama", "9931=llama.service"]
    for (var i = 0; i < bad.length; i++)
      compare(Model.parseUnits(bad[i]).error, "invalid units", "refused: " + String(bad[i]))
  }

  function test_unit_for() {
    var map = Model.parseUnits("9931=llama").map
    compare(Model.unitFor(9931, map), { name: "llama", kind: "service" })
    compare(Model.unitFor(18080, map), { name: "motri-llama-server-18080", kind: "transient" })
    compare(Model.unitFor(18080, { "18080": "pipewire" }), { name: "motri-llama-server-18080", kind: "transient" })
    // The helper's unit: a service only under the llama rule; the transient name stays valid
    var svc = Model.validateServer({ port: 19931, unit: "pipewire", unitKind: "service" })
    compare(svc.unit, "motri-llama-server-19931")
    compare(svc.unitKind, "transient")
    var tr = Model.validateServer({ port: 18080, unit: "motri-llama-server-18080", unitKind: "transient" })
    compare(tr.unit, "motri-llama-server-18080")
    compare(tr.unitKind, "transient")
    // The 2.x name (milos-llama-server-<port>) is not the widget's unit any more (3.0.0, no legacy)
    var old = Model.validateServer({ port: 18080, unit: "milos-llama-server-18080", unitKind: "transient" })
    compare(old.unit, "motri-llama-server-18080")
    compare(Model.validateServer({ port: 9931, unit: "llama", unitKind: "service" }).unitKind, "service")
  }

  // serverProgram (owner pick 2026-12-10): one program for every port without a unit, empty by
  // default; an absolute or ~/ path from [A-Za-z0-9._/+-], no empty, . or .. segment, at most 256
  // characters, no arguments. The helper repeats this and checks the file itself.
  function test_parse_program() {
    compare(Model.parseProgram(""), { program: "", error: "" })
    compare(Model.parseProgram(undefined), { program: "", error: "" })
    compare(Model.parseProgram("   "), { program: "", error: "" })
    compare(Model.parseProgram("~/.local/bin/llama-start"), { program: "~/.local/bin/llama-start", error: "" })
    compare(Model.parseProgram(" /usr/bin/llama-server "), { program: "/usr/bin/llama-server", error: "" })
    compare(Model.parseProgram("/opt/x_y/run+1.sh").error, "")
    compare(Model.parseProgram("/" + "x".repeat(255)).error, "")
    var bad = ["relative/x", "x", "~", "~/", "/", "~user/x", "/a/../b", "/a/./b", "/a//b", "/a/", "~/a/..",
               "/a b", "/a;id", "/a$x", "/a\nb", "/a<b>", "$HOME/x", "/a,b", "/usr/bin/x --port 1",
               "/" + "x".repeat(256), null, 42, {}, ["/usr/bin/x"], "/ａ"]
    for (var i = 0; i < bad.length; i++) {
      var r = Model.parseProgram(bad[i])
      compare(r.error, "invalid serverProgram", "refused: " + String(bad[i]))
      compare(r.program, "")
    }
  }

  // The helper's arguments after the script path: a program goes only to start and restart of a
  // port without a unit; null when there is nothing to start
  function test_ctl_args() {
    var units = Model.parseUnits("9941=llama").map
    var prog = "/usr/bin/llama-start"
    compare(Model.ctlArgs("start", 9940, "", units, prog), ["start", "9940", prog])
    compare(Model.ctlArgs("restart", 9940, "", units, "~/a"), ["restart", "9940", "~/a"])
    compare(Model.ctlArgs("stop", 9940, "", units, prog), ["stop", "9940"])
    compare(Model.ctlArgs("logs", 9940, "", units, prog), ["logs", "9940"])
    compare(Model.ctlArgs("start", 9941, "", units, prog), ["start", "9941", "llama"])
    compare(Model.ctlArgs("restart", 9941, "", units, prog), ["restart", "9941", "llama"])
    compare(Model.ctlArgs("stop", 9941, "", units, prog), ["stop", "9941", "llama"])
    compare(Model.ctlArgs("load", 9941, "m1", units, prog), ["load", "9941", "m1"])
    compare(Model.ctlArgs("unload", 9940, "m1", units, ""), ["unload", "9940", "m1"])
    compare(Model.ctlArgs("start", 9940, "", units, ""), null)
    compare(Model.ctlArgs("restart", 9940, "", units, ""), null)
    compare(Model.ctlArgs("stop", 9940, "", units, ""), ["stop", "9940"])
    compare(Model.ctlArgs("start", 9941, "", units, ""), ["start", "9941", "llama"])
    // a value that is not a valid program never reaches the argv
    compare(Model.ctlArgs("start", 9940, "", units, "/a;id"), null)
  }

  function test_program_missing() {
    var units = Model.parseUnits("9941=llama").map
    compare(Model.programMissing(9940, units, ""), true)
    compare(Model.programMissing(9940, units, "/usr/bin/llama-start"), false)
    compare(Model.programMissing(9941, units, ""), false)
  }

  // Review R2-7: a failure text that already ends with a period gets no second one
  function test_failure_text_one_period() {
    var t = Model.failureText({ failed: Model.NO_PROGRAM, ran: 0, steps: [] })
    compare(t.indexOf(".."), -1, t)
    compare(t.indexOf("Switch failed: No server program"), 0, t)
  }

  // ---- validate(): closed schema over the helper's JSON ----
  function test_validate_rejects_non_objects() {
    compare(Model.validate(null).error, "unreadable helper output")
    compare(Model.validate([]).error, "unreadable helper output")
    compare(Model.validate("ready").error, "unreadable helper output")
    compare(Model.validate({ v: 2, server: "ready" }).error, "unreadable helper output")
    compare(Model.validate({ v: 3, servers: "x" }).error, "unreadable helper output")
  }

  function test_validate_error_is_cleaned() {
    var v = Model.validate({ error: "bad‮<b>x</b>" + "y".repeat(300) })
    verify(v.error.length <= 120)
    verify(v.error.indexOf("‮") < 0)
  }

  function test_validate_caps_servers_and_ports() {
    var many = []
    for (var i = 1; i <= 9; i++) many.push(single(i))
    many.push({ port: 70000, server: "ready" })
    many.push("x")
    var v = Model.validate(raw(many))
    compare(v.servers.length, 4)
    var bad = Model.validate(raw([{ port: "8080", server: "ready" }, { port: 0, server: "ready" }]))
    compare(bad.servers.length, 0)
  }

  function test_validate_unknown_enums_fall_back() {
    var s = Model.validateServer({ port: 1, server: "<b>ready</b>", unitState: "active; rm", unitKind: "x",
                                   role: "admin", metricsState: "ok!", slotsState: 7 })
    compare(s.server, "error")
    compare(s.unitState, "unknown")
    compare(s.unitKind, "transient")
    compare(s.role, "")
    compare(s.metricsState, "unavailable")
    compare(s.slotsState, "unavailable")
    compare(Model.validate({ v: 3, mode: "full;id", servers: [] }).mode, "bar")
  }

  function test_validate_unit_and_owner_names() {
    var s = Model.validateServer({ port: 9931, server: "ready", unit: "llama", unitKind: "service",
                                   owner: "app-<b>.service", ownerSeen: "yes" })
    compare(s.unit, "llama")
    compare(s.owner, "")
    compare(s.ownerSeen, false)
    compare(Model.validateServer({ port: 1, unit: "../../x" }).unit, "motri-llama-server-1")
  }

  function test_validate_numbers_in_range() {
    var s = Model.validateServer({ port: 1, server: "ready", metrics: {
      predicted_tokens_seconds: 21.5, prompt_tokens_total: -1, n_tokens_max: Infinity,
      requests_processing: "1", evil: 5 } })
    compare(s.metrics.predicted_tokens_seconds, 21.5)
    compare(s.metrics.prompt_tokens_total, null)
    compare(s.metrics.n_tokens_max, null)
    compare(s.metrics.requests_processing, null)
    verify(s.metrics.evil === undefined, "unknown metric dropped")
  }

  function test_validate_slots() {
    var many = []
    for (var i = 0; i < 40; i++) many.push({ id: i, task: 3, processing: i === 0, n_decoded: 9 })
    many.push("x")
    var s = Model.validateServer({ port: 1, server: "ready", slots: many })
    compare(s.slots.length, 16)
    compare(s.slots[0].processing, true)
    compare(s.slots[1].processing, false)
    compare(Model.validateServer({ port: 1, server: "ready", slots: null }).slots, null)
    compare(Model.validateServer({ port: 1, server: "ready", slots: [] }).slots.length, 0)
  }

  function test_validate_props_identifiers() {
    var s = Model.validateServer({ port: 1, server: "ready", props: {
      alias: "<img src=x>", file: "ok-file.gguf", build: "b1-<script>", n_ctx: "65536",
      sleeping: "yes", vision: true, reasoning: ["low", "<i>", 7, "high"] } })
    compare(s.props.alias, "")
    compare(s.props.file, "ok-file.gguf")
    compare(s.props.build, "")
    compare(s.props.n_ctx, null)
    compare(s.props.sleeping, false)
    compare(s.props.vision, true)
    compare(s.props.reasoning, ["low", "high"])
  }

  function test_validate_router_models() {
    var models = [m("inkling-mini", "loaded", { slots: [{ id: 0, processing: true, n_decoded: 4 }] }),
                  m("<img src=x>", "loaded"), m("ok", "<b>loaded</b>"), m("bad", "unloaded", { failed: true, exitCode: 1 }),
                  m("x".repeat(200), "loaded"), "junk", m("inkling-mini", "unloaded")]
    for (var i = 0; i < 20; i++) models.push(m("m" + i, "unloaded"))
    var s = Model.validateServer(router(9931, models, { modelsTotal: 1e20 }))
    compare(s.role, "router")
    compare(s.models.length, 16)
    compare(s.models[0].id, "inkling-mini")
    compare(s.models[0].slots[0].n_decoded, 4)
    compare(s.models[1].id, "ok")
    compare(s.models[1].status, "unknown")
    compare(s.models[2].failed, true)
    compare(s.models[2].exitCode, 1)
    compare(s.models[3].id, "m0", "duplicate id dropped")
    compare(s.modelsTotal, null)
    compare(Model.validateServer(single(8080)).models, null)
  }

  function test_validate_gpu() {
    var v = Model.validate(raw([], { name: "RTX‮<b>", mem_used_mib: 788,
      mem_total_mib: 0, util_pct: 101, temp_c: 52, power_w: 14 }))
    compare(v.gpu.name, "RTX<b>")
    compare(v.gpu.memUsed, 788)
    compare(v.gpu.memTotal, null)
    compare(v.gpu.util, null)
    compare(v.gpu.temp, 52)
  }

  // ---- serverState(): what one single server is doing ----
  function test_state_from_slots() {
    var busy = Model.validateServer(single(1, { slots: [{ id: 0, task: 1, processing: true, n_decoded: 5 }] }))
    compare(Model.serverState(busy), "generating")
    var prefill = Model.validateServer(single(1, { slots: [{ id: 0, task: 1, processing: true, n_decoded: 0 }] }))
    compare(Model.serverState(prefill), "prefill")
    compare(Model.serverState(Model.validateServer(single(1))), "idle")
  }

  function test_state_without_slots_never_claims_idle() {
    var running = Model.validateServer(single(1, { slots: null, metrics: { requests_processing: 1 } }))
    compare(Model.serverState(running), "generating")
    var unknown = Model.validateServer(single(1, { slots: null, metrics: null }))
    compare(Model.serverState(unknown), "ready")
  }

  function test_state_from_server_and_unit() {
    compare(Model.serverState(null), "unknown")
    function st(o) { o.port = 1; return Model.serverState(Model.validateServer(o)) }
    compare(st({ server: "loading" }), "loading")
    compare(st({ server: "foreign" }), "foreign")
    // E-03/E-05: a port that did not answer is unknown, never "busy"
    compare(st({ server: "timeout" }), "timeout")
    compare(st({ server: "skipped" }), "skipped")
    compare(st({ server: "ready", role: null }), "norole")
    compare(st({ server: "off", unitState: "activating" }), "starting")
    compare(st({ server: "off", unitState: "failed" }), "failed")
    compare(st({ server: "off", unitState: "inactive" }), "off")
  }

  // ---- instances and GPU holders ----
  function test_instances_and_holders() {
    var info = Model.validate(raw([
      single(8080),
      router(9931, [m("inkling-mini", "loading"), m("other", "unloaded"), m("bad", "unloaded", { failed: true }),
                    m("zz", "sleeping")])]))
    var ins = Model.instances(info)
    compare(ins.length, 5)
    compare(ins[0].key, "8080")
    compare(ins[0].name, "qwen4")
    compare(ins[0].state, "idle")
    compare(ins[1].key, "9931/inkling-mini")
    compare(ins[1].state, "loading")
    compare(ins[2].state, "unloaded")
    compare(ins[3].state, "failed")
    compare(ins[4].state, "sleeping")
    var h = Model.holders(info)
    // E-10/S-04: a sleeping router model is a holder (any request reloads it)
    compare(h.length, 3)
    compare(h[0].key, "8080")
    compare(h[1].key, "9931/inkling-mini")
    compare(h[2].key, "9931/zz")
    // An off single server and a router with nothing loaded hold nothing
    var none = Model.validate(raw([single(8080, { server: "off", unitState: "inactive", slots: null, props: null }),
                                   router(9931, [m("inkling-mini", "unloaded")])]))
    compare(Model.holders(none).length, 0)
    // A unit that is starting already claims the GPU
    var starting = Model.validate(raw([single(8080, { server: "off", unitState: "activating", props: null })]))
    compare(Model.holders(starting).length, 1)
  }

  // ---- swap guard: plan ----
  function test_plan_direct_when_gpu_is_free() {
    var info = Model.validate(raw([single(8080, { server: "off", unitState: "inactive", slots: null, props: null }),
                                   router(9931, [m("inkling-mini", "unloaded")])]))
    var p = Model.plan(info, { action: "load", port: 9931, model: "inkling-mini" }, {})
    compare(p.blocked, "")
    compare(p.switching, false)
    compare(p.steps, [{ action: "load", port: 9931, model: "inkling-mini" }])
  }

  function test_plan_switch_from_single_to_router_model() {
    var info = Model.validate(raw([single(8080), router(9931, [m("inkling-mini", "unloaded")])]))
    var p = Model.plan(info, { action: "load", port: 9931, model: "inkling-mini" }, {})
    compare(p.switching, true)
    compare(p.steps, [{ action: "stop", port: 8080, model: "" }, { action: "load", port: 9931, model: "inkling-mini" }])
    verify(p.label.indexOf("inkling-mini") >= 0, p.label)
  }

  function test_plan_switch_from_router_model_to_single() {
    var info = Model.validate(raw([single(8080, { server: "off", unitState: "inactive", slots: null, props: null }),
                                   router(9931, [m("inkling-mini", "loaded")])]))
    var p = Model.plan(info, { action: "start", port: 8080 }, {})
    compare(p.switching, true)
    compare(p.steps, [{ action: "unload", port: 9931, model: "inkling-mini" }, { action: "start", port: 8080, model: "" }])
  }

  // Renamed (PR 5 review CR-4): a router start while the GPU is held is a switch, not a free start
  function test_plan_router_start_is_a_switch_while_the_gpu_is_held() {
    // Pin changed 2026-12-10 (review finding 3, owner's pick "Switch"): llama.cpp b12977 loads the
    // models a preset marks load-on-startup when the router starts, so a router start while qwen4
    // holds the GPU is a switch like any other start
    var info = Model.validate(raw([single(8080), router(9931, [], { server: "off", role: null, unitState: "inactive",
                                                                     models: null })]))
    var p = Model.plan(info, { action: "start", port: 9931 }, { "9931": "router" })
    compare(p.blocked, "")
    compare(p.switching, true)
    compare(p.steps, [{ action: "stop", port: 8080, model: "" }, { action: "start", port: 9931, model: "" }])
    compare(Model.chipLabel(p, "start"), "start · replaces qwen4")
    // with nothing on the GPU it stays a plain start
    var free = Model.validate(raw([off8080(), router(9931, [], { server: "off", role: null, unitState: "inactive",
                                                                 models: null })]))
    var pf = Model.plan(free, { action: "start", port: 9931 }, { "9931": "router" })
    compare(pf.switching, false)
    compare(pf.steps, [{ action: "start", port: 9931, model: "" }])
    // one seen as a single server this session needs the switch
    compare(Model.plan(info, { action: "start", port: 9931 }, { "9931": "single" }).steps,
            [{ action: "stop", port: 8080, model: "" }, { action: "start", port: 9931, model: "" }])
  }

  // ---- PR 6 review CR-2: a widget unit on a port outside `ports` may hold the GPU unseen ----
  function offAt(port) { return single(port, { server: "off", unitState: "inactive", slots: null, props: null }) }

  function test_validate_unwatched() {
    compare(Model.validate(raw([offAt(18080)])).unwatched, [], "an answer without the field lists none")
    var r = raw([offAt(18080)])
    r.unwatched = null
    compare(Model.validate(r).unwatched, null, "null stays unknown")
    r.unwatched = "junk"
    compare(Model.validate(r).unwatched, null, "anything but a list is unknown")
    r.unwatched = [{ port: 18082, unit: "motri-llama-server-18082", state: "active" },
                   { port: 18085, unit: "milos-llama-server-18085", state: "activating" }]
    compare(Model.validate(r).unwatched, r.unwatched)
    // PR 8 review R2-4: an entry that does not fit makes the whole list unknown (fails closed)
    var bad = [{ port: 18083, unit: "motri-llama-server-18084", state: "active" },
               { port: 18083, unit: "llama<b>", state: "active" },
               { port: 18084, unit: "milos-llama-server-18084", state: "inactive" }, "junk"]
    for (var b = 0; b < bad.length; b++) {
      r.unwatched = [{ port: 18082, unit: "motri-llama-server-18082", state: "active" }, bad[b]]
      compare(Model.validate(r).unwatched, null, JSON.stringify(bad[b]))
    }
    var many = []
    for (var i = 0; i < 12; i++) many.push({ port: 18100 + i, unit: "motri-llama-server-" + (18100 + i), state: "active" })
    r.unwatched = many
    compare(Model.validate(r).unwatched.length, 8)
  }

  function test_plan_blocks_on_unwatched_units() {
    var r = raw([offAt(18080), router(18081, [m("inkling-mini", "unloaded")])])
    r.unwatched = [{ port: 18085, unit: "milos-llama-server-18085", state: "active" }]
    var info = Model.validate(r)
    var p = Model.plan(info, { action: "load", port: 18081, model: "inkling-mini" }, {})
    compare(p.steps, [])
    // PR 8 review rounds 6 and 7: stopping is the only advice (an added port may still read
    // another unit's name, so "add the port" did not always help), and the unit comes first
    compare(p.blocked, "milos-llama-server-18085 is active on unwatched port 18085."
      + " Stop it: systemctl --user stop milos-llama-server-18085.service. Nothing was changed.")
    var own = raw([offAt(18080)])
    own.unwatched = [{ port: 18086, unit: "motri-llama-server-18086", state: "refreshing" }]
    compare(Model.plan(Model.validate(own), { action: "start", port: 18080 }, {}).blocked,
      "motri-llama-server-18086 is refreshing on unwatched port 18086."
      + " Stop it: systemctl --user stop motri-llama-server-18086.service. Nothing was changed.")
    // rounds 4 and 5: a unit on a watched port under the name the poll does not read for it
    var r4 = raw([offAt(18080), offAt(18081)])
    r4.unwatched = [{ port: 18081, unit: "motri-llama-server-18081", state: "active" }]
    compare(Model.plan(Model.validate(r4), { action: "start", port: 18080 }, {}).blocked,
      "motri-llama-server-18081 is active on port 18081 under another name."
      + " Stop it: systemctl --user stop motri-llama-server-18081.service. Nothing was changed.")
    // round 7: the panel cuts a flash at 160 characters (BarWidget.setFlash); with the longest
    // state and a five-digit port, both texts keep the whole stop command within them
    var longest = [18081, 18087]
    for (var k = 0; k < longest.length; k++) {
      r4.unwatched = [{ port: longest[k], unit: "milos-llama-server-" + longest[k], state: "deactivating" }]
      var cut = Model.plain(Model.plan(Model.validate(r4), { action: "start", port: 18080 }, {}).blocked, 160)
      verify(cut.indexOf("Stop it: systemctl --user stop milos-llama-server-" + longest[k] + ".service.") > 0, cut)
    }
    compare(Model.restartBlocked(info, 18081, { "18081": "router" }), p.blocked)
    compare(Model.restartBlocked(info, 18080, {}), p.blocked, "a transient restart too")
    r.unwatched = null
    var unknown = Model.validate(r)
    verify(Model.plan(unknown, { action: "start", port: 18080 }, {}).blocked.indexOf("could not be listed") >= 0)
    verify(Model.restartBlocked(unknown, 18080, {}).indexOf("could not be listed") >= 0)
    r.unwatched = []
    compare(Model.plan(Model.validate(r), { action: "load", port: 18081, model: "inkling-mini" }, {}).blocked, "")
  }

  // ---- PR 6 review CR-3: a switch to a transient start checks the program before it releases ----
  function test_start_swap_checks_the_program_first() {
    var info = Model.validate(raw([offAt(18080), router(18081, [m("inkling-mini", "loaded")])]))
    var r = Model.startSwap(info, { action: "start", port: 18080 }, {}, 10000, 9000, 4000)
    compare(r.run, { action: "check", port: 18080, model: "" })
    compare(r.swap.steps, [{ action: "check", port: 18080, model: "" },
                           { action: "unload", port: 18081, model: "inkling-mini" },
                           { action: "start", port: 18080, model: "" }])
    compare(Model.stepLabel(r.run), "check the server program for port 18080")
    verify(Model.stepDone(info, r.run), "the check is done once its command exited 0")
    var bad = Model.stepExit(r.swap, 1, 0, 11000)
    verify(bad.swap.failed.indexOf("check the server program for port 18080") >= 0, bad.swap.failed)
    verify(Model.failureText(bad.swap).indexOf("Nothing else was changed") >= 0, Model.failureText(bad.swap))
    // the unload fails after the check: the check is not listed as something that changed
    var second = Model.withSwap(r.swap, { index: 1, phase: "run", ran: 1 })
    verify(Model.failureText(Model.stepExit(second, 1, 0, 12000).swap).indexOf("Nothing else was changed") >= 0)
    // PR 8 review CR-1: after the check the plan is made again on the poll that follows, and
    // nothing is released unless it still gives the same steps
    var checked = Model.stepExit(r.swap, 0, 0, 11000).swap
    var t = Model.swapTick(checked, info, {}, 12000, 30000)
    compare(t.run, { action: "unload", port: 18081, model: "inkling-mini" })
    // a failed poll after the check waits like a release step (round 2): no advance, no failure yet
    t = Model.swapTick(checked, { error: "helper failed" }, {}, 12000, 30000)
    compare(t.run, null)
    compare(t.swap.failed, "")
    verify(!Model.stepDone({ error: "helper failed" }, r.run), "a check is not done on a failed poll")
    t = Model.swapTick(checked, { error: "helper failed" }, {}, 42000, 30000)
    compare(t.swap.failed, "timed out waiting for a status after the program check")
    var seenRaw = raw([offAt(18080), router(18081, [m("inkling-mini", "loaded")])])
    seenRaw.unwatched = [{ port: 18085, unit: "motri-llama-server-18085", state: "active" }]
    t = Model.swapTick(checked, Model.validate(seenRaw), {}, 12000, 30000)
    compare(t.run, null)
    verify(t.swap.failed.indexOf("stopped before anything was released: motri-llama-server-18085 is active on unwatched port 18085") === 0,
           t.swap.failed)
    // round 2: the reason's "Nothing was changed" is not said twice
    var said = Model.failureText(t.swap)
    verify(said.indexOf("Nothing was changed") < 0 && said.indexOf("Nothing else was changed.") >= 0, said)
    var moved = Model.validate(raw([offAt(18080), router(18081, [m("inkling-mini", "loaded"), m("qwen-small", "loaded")])]))
    t = Model.swapTick(checked, moved, {}, 12000, 30000)
    compare(t.run, null)
    compare(t.swap.failed, "the status changed after the check, so nothing was released")
    // PR 8 review CR-2: a re-plan refused before the last step does not say "Nothing was changed"
    var unloaded = raw([offAt(18080), router(18081, [m("inkling-mini", "unloaded")])])
    unloaded.unwatched = seenRaw.unwatched
    var mid = Model.withSwap(r.swap, { index: 1, phase: "wait", ran: 2, since: 12000 })
    t = Model.swapTick(mid, Model.validate(unloaded), {}, 13000, 30000)
    compare(t.run, null)
    var text = Model.failureText(t.swap)
    verify(text.indexOf("Nothing was changed") < 0, text)
    verify(text.indexOf("Already done: unload inkling-mini on 18081.") >= 0, text)
    // no check: a plain start (it checks itself), a load, a mapped unit's start
    var free = Model.validate(raw([offAt(18080), router(18081, [m("inkling-mini", "unloaded")])]))
    compare(Model.startSwap(free, { action: "start", port: 18080 }, {}, 10000, 9000, 4000).swap.steps,
            [{ action: "start", port: 18080, model: "" }])
    var held = Model.validate(raw([single(18080), router(18081, [m("inkling-mini", "unloaded")])]))
    compare(Model.startSwap(held, { action: "load", port: 18081, model: "inkling-mini" }, {}, 10000, 9000, 4000).run.action,
            "stop")
    var mapped = Model.validate(raw([single(18080), offService(18081)]))
    compare(Model.startSwap(mapped, { action: "start", port: 18081 }, { "18081": "router" }, 10000, 9000, 4000).run.action,
            "stop")
    compare(Model.ctlArgs("check", 18080, "", {}, "/opt/llama/llama-server"), ["check", "18080", "/opt/llama/llama-server"])
    compare(Model.ctlArgs("check", 18080, "", {}, ""), null)
  }

  // Issue 3: the release steps follow the order of the ports and of each router's models. The same
  // releases in another order are the same plan, so the switch goes on; other releases still stop it
  function test_swap_check_ignores_the_release_order() {
    function held(models) {
      return Model.validate(raw([offAt(18080), router(18081, models.map(function(id) { return m(id, "loaded") })),
                                 router(18082, [m("gemma", "loaded")])]))
    }
    var r = Model.startSwap(held(["qwen-a", "qwen-b"]), { action: "start", port: 18080 }, {}, 10000, 9000, 4000)
    compare(r.swap.steps.map(function(s) { return s.action + " " + s.port + " " + s.model }),
            ["check 18080 ", "unload 18081 qwen-a", "unload 18081 qwen-b", "unload 18082 gemma", "start 18080 "])
    var checked = Model.stepExit(r.swap, 0, 0, 11000).swap
    var t = Model.swapTick(checked, held(["qwen-b", "qwen-a"]), {}, 12000, 30000)
    compare(t.swap.failed, "")
    compare(t.run, { action: "unload", port: 18081, model: "qwen-a" })
    compare(t.swap.steps, r.swap.steps, "the steps shown to the user stay the planned ones")
    // as many releases, but one of another model; one more; one fewer
    var other = [["qwen-a", "qwen-c"], ["qwen-b", "qwen-a", "qwen-c"], ["qwen-b"]]
    for (var i = 0; i < other.length; i++) {
      t = Model.swapTick(checked, held(other[i]), {}, 12000, 30000)
      compare(t.run, null, other[i].join())
      compare(t.swap.failed, "the status changed after the check, so nothing was released", other[i].join())
    }
  }

  // Issue 3 and PR 5 review 1: the commands follow the current ports and units, so a status that was
  // asked for with others decides nothing: no plan, no check step, no restart, until a new poll
  function test_status_of_other_settings_is_no_status() {
    compare(Model.statusAt(9000, "18080 18080=llama", "18080 18080=llama"), 9000)
    compare(Model.statusAt(9000, "18080 ", "18080 18080=llama"), 0, "a unit was mapped")
    compare(Model.statusAt(9000, "18080 18080=llama", "18080 "), 0, "a unit was unmapped")
    var stale = "The status is not fresh; checking again. Click once more in a moment."
    // 18080 was just mapped: this poll still calls it a transient port, so a known single server
    var mapped = Model.validate(raw([offAt(18080), router(18081, [m("inkling-mini", "loaded")])]))
    var r = Model.startSwap(mapped, { action: "start", port: 18080 }, {}, 10000, 0, 4000)
    compare([r.swap, r.run, r.flash, r.poll], [null, null, stale, true])
    // 18080 was just unmapped: its restart would run serverProgram, not the unit this poll saw. A
    // merely old status does not stop the restart of a mapped single server, as before
    var unmapped = Model.validate(raw([single(18080, { unit: "llama-qwen", unitKind: "service", owner: "llama-qwen" })]))
    compare(Model.restartBlocked(unmapped, 18080, {}, 100000, 0, 10000), stale)
    compare(Model.restartBlocked(unmapped, 18080, {}, 100000, 50000, 10000), "")
  }

  // ---- PR 5 review R2-5: a click goes to the row that was pressed, or nowhere ----
  function test_same_target() {
    verify(Model.sameTarget("18081/inkling-mini", "18081/inkling-mini"))
    verify(!Model.sameTarget("18081/inkling-mini", "18081/qwen4"), "the row now shows another model")
    verify(Model.sameTarget("", ""), "a chip without a key")
    verify(!Model.sameTarget(undefined, ""))
  }

  // ---- PR 7 review CR2-1: the note for a server the widget did not start ----
  function test_outside_note() {
    var s = single(18080, { owner: "milos-llama-server-18080", ownerSeen: true })
    compare(Model.outsideNote(s), "Started by Motri 2.x: stop it with systemctl --user stop milos-llama-server-18080.service,"
      + " then start it here.")
    s.owner = "llama-qwen"
    compare(Model.outsideNote(s), "Started by llama-qwen.service: map it in the units setting (18080=llama-qwen) to"
      + " control it here.")
    // PR 8 review CR-3: the widget's own unit for another port
    s.owner = "motri-llama-server-18081"
    compare(Model.outsideNote(s), "Started by the widget's unit for port 18081: stop it with systemctl --user stop"
      + " motri-llama-server-18081.service.")
    s.owner = "app-foo"
    compare(Model.outsideNote(s), "Started outside the widget: stop it where it was started.")
    s.owner = "llama-qwen"
    s.ownerSeen = false
    compare(Model.outsideNote(s), "Started outside the widget: stop it where it was started.")
  }

  // ---- N-01: a guessed role (service port not seen this session) decides nothing ----
  function offService(port, extra) {
    var o = router(port, [], { server: "off", role: null, unitState: "inactive", models: null,
                               modelsState: "unavailable", modelsTotal: null })
    for (var k in extra) o[k] = extra[k]
    return o
  }

  function test_role_known_only_when_seen_or_transient() {
    compare(Model.roleKnown(Model.validateServer(single(8080)), {}), true, "ready with a role")
    compare(Model.roleKnown(Model.validateServer(off8080()), {}), true, "transient: single by construction")
    var offS = Model.validateServer(offService(9931))
    compare(Model.roleKnown(offS, {}), false, "service never seen")
    compare(Model.roleKnown(offS, { "9931": "router" }), true, "hint from this session")
    compare(Model.roleKnown(offS, { "9931": "bogus" }), false, "a bad hint is no hint")
    // a role field on a port that does not answer is not a role seen now
    compare(Model.roleKnown(Model.validateServer(offService(9931, { role: "router" })), {}), false)
    compare(Model.roleFor(offS, {}), "router", "the guess stays for display")
  }

  function test_plan_start_on_guessed_role_refused_while_gpu_held() {
    // 9931 off, never seen, qwen4 ready on 8080: refused, nothing changed
    var info = Model.validate(raw([single(8080), offService(9931)]))
    var p = Model.plan(info, { action: "start", port: 9931 }, {})
    verify(p.blocked.indexOf("Port 9931 has not answered in this session") >= 0, p.blocked)
    verify(p.blocked.indexOf("8080") >= 0, "names the holder: " + p.blocked)
    verify(p.blocked.indexOf("start it while nothing is loaded") >= 0, p.blocked)
    compare(p.steps, [])
    compare(p.switching, false)
    compare(Model.chipLabel(p, "start"), "start", "the chip keeps its plain label")
    var r = Model.startSwap(info, { action: "start", port: 9931 }, {}, 10000, 9000, 4000)
    compare(r.swap, null)
    compare(r.run, null)
    compare(r.flash, p.blocked, "the click shows the reason")
    // the review's trigger: a single-model server under a service unit, inkling loaded on 9931
    var info2 = Model.validate(raw([offService(8080, { unit: "llama-qwen4", owner: "llama-qwen4" }),
                                    router(9931, [m("inkling-mini", "loaded")])]))
    var p2 = Model.plan(info2, { action: "start", port: 8080 }, {})
    verify(p2.blocked.indexOf("Port 8080 has not answered in this session") >= 0, p2.blocked)
    verify(p2.blocked.indexOf("inkling-mini") >= 0, p2.blocked)
    compare(p2.steps, [])
    // the same port seen as a single server this session: the normal switch
    compare(Model.plan(info2, { action: "start", port: 8080 }, { "8080": "single" }).steps,
            [{ action: "unload", port: 9931, model: "inkling-mini" }, { action: "start", port: 8080, model: "" }])
  }

  function test_plan_start_on_guessed_role_when_nothing_holds() {
    // (c) both off, 9931's role never seen, nothing holds: a plain start either way
    var info = Model.validate(raw([off8080(), offService(9931)]))
    var p = Model.plan(info, { action: "start", port: 9931 }, {})
    compare(p.blocked, "")
    compare(p.switching, false)
    compare(p.steps, [{ action: "start", port: 9931, model: "" }])
    var p2 = Model.plan(info, { action: "start", port: 8080 }, {})
    compare(p2.blocked, "")
    compare(p2.steps, [{ action: "start", port: 8080, model: "" }])
    // a router with nothing loaded holds nothing either
    var info3 = Model.validate(raw([offService(8080, { unit: "llama-qwen4" }), router(9931, [m("inkling-mini", "unloaded")])]))
    compare(Model.plan(info3, { action: "start", port: 8080 }, {}).steps, [{ action: "start", port: 8080, model: "" }])
  }

  function test_guessed_role_starting_is_unknown() {
    // a service port never seen whose unit runs while it does not answer: unknown, blocks everything
    var running = ["active", "activating", "reloading"]
    for (var i = 0; i < running.length; i++) {
      var starting = offService(9931, { unitState: running[i] })
      var info = Model.validate(raw([off8080(), starting]))
      var u = Model.unknownPorts(info, {})
      compare(u.length, 1, running[i])
      verify(u[0].why.indexOf("has not said whether it is a router") >= 0, u[0].why)
      startBlocked([off8080(), starting], {}, "9931 " + running[i] + ", role never seen")
      compare(Model.holders(info, {}).length, 0, "unknown never holds")
      // a load elsewhere is blocked too
      var info2 = Model.validate(raw([offService(8081, { unit: "llama-other", unitState: running[i] }),
                                      router(9931, [m("inkling-mini", "unloaded")])]))
      var p2 = Model.plan(info2, { action: "load", port: 9931, model: "inkling-mini" }, {})
      verify(p2.blocked.indexOf("Port 8081") >= 0, running[i] + ": " + p2.blocked)
      compare(p2.steps, [])
    }
    // answering 503 while never seen: unknown, says it has not said its role
    var loading = Model.validate(raw([off8080(), offService(9931, { server: "loading", unitState: "active" })]))
    verify(Model.unknownPorts(loading, {})[0].why.indexOf("has not said whether it is a router") >= 0)
    // with a router hint: a known router that is starting holds nothing; answering 503 stays unknown
    var known = Model.validate(raw([off8080(), offService(9931, { unitState: "activating" })]))
    compare(Model.unknownPorts(known, { "9931": "router" }).length, 0)
    compare(Model.plan(known, { action: "start", port: 8080 }, { "9931": "router" }).steps,
            [{ action: "start", port: 8080, model: "" }])
    var known503 = Model.validate(raw([off8080(), offService(9931, { server: "loading", unitState: "active" })]))
    verify(Model.unknownPorts(known503, { "9931": "router" })[0].why.indexOf("router that is still starting") >= 0)
    // a stopped service never seen (inactive, failed) is known and empty
    compare(Model.unknownPorts(Model.validate(raw([off8080(), offService(9931, { unitState: "failed" })])), {}).length, 0)
  }

  // ---- fail closed: any port whose state is not fully known blocks a start or load ----
  function off8080(extra) {
    var o = { server: "off", role: null, unitState: "inactive", slots: null, props: null }
    for (var k in extra) o[k] = extra[k]
    return single(8080, o)
  }

  function startBlocked(servers, hints, why) {
    var info = Model.validate(raw(servers))
    var p = Model.plan(info, { action: "start", port: 8080 }, hints || {})
    verify(p.blocked !== "", why + ": blocked, got steps " + JSON.stringify(p.steps))
    compare(p.steps.length, 0, why)
    compare(p.switching, false, why)
    return p
  }

  function test_plan_blocks_when_router_list_is_not_known() {
    // S-01 / E-02
    var loaded = [m("inkling-mini", "loaded")]
    startBlocked([off8080(), router(9931, [], { modelsState: "unavailable", modelsTotal: null })], {}, "list did not answer")
    startBlocked([off8080(), router(9931, [], { modelsState: "auth", modelsTotal: null })], {}, "list needs a key")
    startBlocked([off8080(), router(9931, [m("inkling-mini", "unloaded")], { modelsTotal: 2 })], {}, "list incomplete")
    startBlocked([off8080(), router(9931, loaded, { modelsTotal: null })], {}, "total unknown")
    startBlocked([off8080(), router(9931, [m("inkling-mini", "unloaded"), m("odd", "<x>")])], {}, "unknown status")
    startBlocked([off8080(), router(9931, [], { server: "loading", role: null, modelsState: "unavailable",
                                               modelsTotal: null, models: null })], {}, "router port answers 503")
    var p = startBlocked([off8080(), router(9931, [], { modelsState: "unavailable", modelsTotal: null })], {}, "msg")
    verify(p.blocked.indexOf("9931") >= 0, p.blocked)
  }

  // Review finding 4 (2026-12-10): a router with more models than the helper lists. The helper
  // lists every model that holds the GPU or has an unknown status first and reports the rest in
  // modelsOmitted; only a left-out model that holds the GPU or whose status is unknown blocks.
  function test_router_list_with_left_out_models() {
    var two = [m("a", "loaded"), m("b", "unloaded")]
    function rs(omitted, total) {
      return Model.validate(raw([off8080(), router(9931, two, { modelsTotal: total === undefined ? 5 : total,
                                                                  modelsOmitted: omitted })]))
    }
    var ok = rs({ count: 3, holding: 0, unknown: 0 })
    compare(ok.servers[1].modelsOmitted, { count: 3, holding: 0, unknown: 0 }, "kept by validation")
    compare(Model.unknownWhy(ok.servers[1], {}), "", "left-out models that hold nothing")
    var p = Model.plan(ok, { action: "load", port: 9931, model: "b" }, {})
    compare(p.blocked, "")
    compare(p.steps, [{ action: "unload", port: 9931, model: "a" }, { action: "load", port: 9931, model: "b" }])
    compare(Model.plan(ok, { action: "start", port: 8080 }, {}).blocked, "")
    var held = rs({ count: 3, holding: 1, unknown: 0 })
    compare(Model.unknownWhy(held.servers[1], {}), "a model it does not list holds the GPU")
    startBlocked([off8080(), router(9931, two, { modelsTotal: 5, modelsOmitted: { count: 3, holding: 1, unknown: 0 } })],
                 {}, "a left-out holder")
    compare(Model.unknownWhy(rs({ count: 3, holding: 0, unknown: 2 }).servers[1], {}), "a model has an unknown status")
    // counts that do not add up, or a malformed field, mean an incomplete list
    compare(Model.unknownWhy(rs({ count: 2, holding: 0, unknown: 0 }).servers[1], {}), "its model list is incomplete")
    compare(rs(null).servers[1].modelsOmitted, null, "null: no field")
    compare(Model.unknownWhy(rs(null).servers[1], {}), "its model list is incomplete", "null, 2 of 5 listed")
    // PR 5 review R2-4: a field that is there but malformed fails closed, even when the count adds up
    var bad = ["3", { count: 3 }, { count: 3, holding: -1, unknown: 0 }, { count: 3, holding: 0.5, unknown: 0 },
               { count: 3, holding: 2, unknown: 2 }, { count: "3", holding: 0, unknown: 0 }, { count: 0, holding: 1, unknown: 0 }]
    for (var i = 0; i < bad.length; i++) {
      var s = rs(bad[i]).servers[1]
      compare(s.modelsOmitted, { invalid: true }, JSON.stringify(bad[i]))
      compare(Model.unknownWhy(s, {}), "its model list is incomplete", JSON.stringify(bad[i]))
      compare(Model.unknownWhy(rs(bad[i], 2).servers[1], {}), "its model list is incomplete",
              JSON.stringify(bad[i]) + " with every entry listed")
    }
    // without the field, a complete list still needs nothing more
    compare(Model.unknownWhy(rs(undefined, 2).servers[1], {}), "")
    compare(Model.unknownWhy(rs(null, 2).servers[1], {}), "")
  }

  function test_plan_blocks_on_unknown_port_states() {
    // E-03 / E-05: error, foreign, timeout, skipped are unknown, not holders, and block
    var states = ["error", "foreign", "timeout", "skipped"]
    for (var i = 0; i < states.length; i++) {
      var odd = router(9931, [], { server: states[i], role: null, modelsState: "unavailable", modelsTotal: null,
                                   models: null })
      startBlocked([off8080(), odd], {}, "9931 " + states[i])
      var info = Model.validate(raw([off8080(), odd]))
      compare(Model.holders(info, {}).length, 0, states[i] + " is not a holder")
      verify(Model.unknownPorts(info, {}).length === 1, states[i] + " listed as unknown")
      // the single port in that state blocks a load on the router too
      var info2 = Model.validate(raw([off8080({ server: states[i] }), router(9931, [m("inkling-mini", "unloaded")])]))
      var p2 = Model.plan(info2, { action: "load", port: 9931, model: "inkling-mini" }, {})
      verify(p2.blocked !== "", "8080 " + states[i] + " blocks a load")
      compare(p2.steps.length, 0)
    }
    compare(Model.validateServer({ port: 1, server: "skipped" }).server, "skipped")
    verify(Model.stateLabel("skipped") !== "skipped", "skipped has a label")
    verify(Model.stateLabel("timeout").indexOf("busy") < 0, "timeout is not shown as busy")
  }

  function test_plan_blocks_on_ready_port_without_role() {
    // E-06: /props did not answer, role null: unknown, never a holder, never a stop step
    var noRole = router(9931, [], { role: null, models: null, modelsState: "unavailable", modelsTotal: null })
    var info = Model.validate(raw([off8080(), noRole]))
    compare(Model.holders(info, {}).length, 0)
    compare(Model.holders(info, { "9931": "router" }).length, 0)
    var p = startBlocked([off8080(), noRole], { "9931": "router" }, "ready router without role")
    var p2 = startBlocked([off8080(), noRole], { "9931": "single" }, "ready port without role, hint single")
    // a transient port in the same state blocks a load
    var info3 = Model.validate(raw([single(8080, { role: null, props: null }), router(9931, [m("inkling-mini", "unloaded")])]))
    var p3 = Model.plan(info3, { action: "load", port: 9931, model: "inkling-mini" }, {})
    verify(p3.blocked !== "")
    compare(p3.steps.length, 0)
  }

  function test_plan_blocks_on_unknown_unit_state() {
    // E-17: an off single server whose unit state is unknown may be starting
    var info = Model.validate(raw([off8080({ unitState: "unknown" }), router(9931, [m("inkling-mini", "unloaded")])]))
    var p = Model.plan(info, { action: "load", port: 9931, model: "inkling-mini" }, {})
    verify(p.blocked !== "", "unknown unit state blocks")
    // a running holder whose unit state is unknown: say so, not "did not start it"
    var info2 = Model.validate(raw([single(8080, { unitState: "unknown" }), router(9931, [m("inkling-mini", "unloaded")])]))
    var p2 = Model.plan(info2, { action: "load", port: 9931, model: "inkling-mini" }, {})
    verify(p2.blocked.indexOf("could not be read") >= 0, p2.blocked)
  }

  function test_role_of_a_port_that_does_not_answer() {
    // E-07 / S-02 / E-23
    var offT = Model.validateServer(off8080())
    compare(Model.roleFor(offT, { "8080": "router" }), "single", "a transient unit is a single server by construction")
    var offS = Model.validateServer(router(9931, [], { server: "off", role: null, unitState: "inactive", models: null }))
    compare(Model.roleFor(offS, {}), "router", "a service never seen: router")
    compare(Model.roleFor(offS, { "9931": "single" }), "single", "seen this session")
    // S-02: a stale router hint on a transient port does not skip the guard
    var info = Model.validate(raw([off8080(), router(9931, [m("inkling-mini", "loaded")])]))
    var p = Model.plan(info, { action: "start", port: 8080 }, { "8080": "router" })
    compare(p.steps, [{ action: "unload", port: 9931, model: "inkling-mini" }, { action: "start", port: 8080, model: "" }])
    compare(Model.chipLabel(p, "start"), "start · replaces inkling-mini")
    compare(Model.chipLabel(Model.plan(info, { action: "load", port: 9931, model: "inkling-mini" }, {}), "load"), "load")
    // hints: last seen role wins, ports no longer configured are dropped
    var h1 = Model.updateRoles({}, Model.validate(raw([router(9931, [])])))
    compare(h1["9931"], "router")
    var h2 = Model.updateRoles(h1, Model.validate(raw([single(9931)])))
    compare(h2["9931"], "single")
    var h3 = Model.updateRoles({ "9931": "router", "7000": "router" }, Model.validate(raw([off8080()])))
    verify(h3["9931"] === undefined && h3["7000"] === undefined, JSON.stringify(h3))
    var h4 = Model.updateRoles({ "9931": "router" }, Model.validate({ error: "x" }))
    compare(h4["9931"], "router", "a failed poll keeps the hints")
  }

  function test_plan_sleeping_model_is_released() {
    // E-10 / S-04
    var info = Model.validate(raw([off8080(), router(9931, [m("inkling-mini", "sleeping")])]))
    var p = Model.plan(info, { action: "start", port: 8080 }, {})
    compare(p.steps, [{ action: "unload", port: 9931, model: "inkling-mini" }, { action: "start", port: 8080, model: "" }])
    compare(Model.stepDone(info, { action: "unload", port: 9931, model: "inkling-mini" }), false)
    // loading a sleeping model releases the other holders first
    var info2 = Model.validate(raw([single(8080), router(9931, [m("inkling-mini", "sleeping")])]))
    compare(Model.plan(info2, { action: "load", port: 9931, model: "inkling-mini" }, {}).steps,
            [{ action: "stop", port: 8080, model: "" }, { action: "load", port: 9931, model: "inkling-mini" }])
  }

  function test_step_done_fails_closed() {
    // E-15 / S-01: a vanished port or model, an incomplete list, an unknown unit: not done
    var unload = { action: "unload", port: 9931, model: "inkling-mini" }
    var stop = { action: "stop", port: 8080, model: "" }
    var none = Model.validate(raw([single(7000)]))
    compare(Model.stepDone(none, unload), false)
    compare(Model.stepDone(none, stop), false)
    compare(Model.stepDone(Model.validate(raw([router(9931, [m("other", "unloaded")])])), unload), false)
    compare(Model.stepDone(Model.validate(raw([router(9931, [m("inkling-mini", "unloaded")], { modelsTotal: 2 })])), unload), false)
    compare(Model.stepDone(Model.validate(raw([router(9931, [m("inkling-mini", "unloaded")], { modelsState: "unavailable" })])), unload), false)
    compare(Model.stepDone(Model.validate(raw([off8080({ unitState: "unknown" })])), stop), false)
    compare(Model.stepDone(Model.validate(raw([off8080({ server: "skipped" })])), stop), false)
    compare(Model.stepDone(Model.validate(raw([router(9931, [m("inkling-mini", "unloaded")])])), unload), true)
  }

  // ---- swap wiring (T-01): request -> plan -> step exits -> polls -> final re-check ----
  function qwenOn() { return Model.validate(raw([single(8080), router(9931, [m("inkling-mini", "unloaded")])])) }
  function allOff() { return Model.validate(raw([off8080(), router(9931, [m("inkling-mini", "unloaded")])])) }

  function test_start_swap() {
    var load = { action: "load", port: 9931, model: "inkling-mini" }
    var r = Model.startSwap(qwenOn(), load, {}, 10000, 9000, 4000)
    compare(r.run, { action: "stop", port: 8080, model: "" })
    compare(r.swap.steps.length, 2)
    compare(r.swap.index, 0)
    compare(r.swap.phase, "run")
    compare(r.swap.since, 10000)
    compare(r.swap.failed, "")
    compare(r.swap.ran, 0)
    // S-03: status older than two poll intervals: no plan, ask for a fresh poll
    var stale = Model.startSwap(qwenOn(), load, {}, 10000, 5000, 4000)
    compare(stale.swap, null)
    compare(stale.run, null)
    compare(stale.poll, true)
    verify(stale.flash !== "")
    compare(Model.startSwap(qwenOn(), load, {}, 10000, 0, 4000).swap, null)
    // blocked: the reason is flashed, nothing runs
    var unknown = Model.validate(raw([off8080(), router(9931, [], { modelsState: "unavailable", modelsTotal: null })]))
    var b = Model.startSwap(unknown, { action: "start", port: 8080 }, {}, 10000, 9000, 4000)
    compare(b.swap, null)
    compare(b.run, null)
    verify(b.flash !== "")
    // E-20: already loaded: a flash, nothing runs
    var held = Model.validate(raw([off8080(), router(9931, [m("inkling-mini", "loaded")])]))
    var a = Model.startSwap(held, load, {}, 10000, 9000, 4000)
    compare(a.swap, null)
    compare(a.run, null)
    verify(a.flash !== "", "already loaded says so")
  }

  function test_step_exit() {
    var r = Model.startSwap(qwenOn(), { action: "load", port: 9931, model: "inkling-mini" }, {}, 10000, 9000, 4000)
    // E-01: exit code 0 with exit status 0 (normal exit) advances to waiting
    var ok = Model.stepExit(r.swap, 0, 0, 11000)
    compare(ok.swap.phase, "wait")
    compare(ok.swap.index, 0)
    compare(ok.swap.since, 11000)
    compare(ok.swap.ran, 1)
    compare(ok.swap.failed, "")
    // a failing command, or a crash (exit status 1), fails the switch
    var bad = Model.stepExit(r.swap, 1, 0, 11000)
    verify(bad.swap.failed.indexOf("stop the server on 8080") >= 0, bad.swap.failed)
    verify(Model.failureText(bad.swap).indexOf("Nothing else was changed") >= 0, Model.failureText(bad.swap))
    verify(Model.stepExit(r.swap, 0, 1, 11000).swap.failed !== "", "crash exit fails")
    verify(Model.stepExit(r.swap, 0, undefined, 11000).swap.failed !== "", "missing status fails")
    // an exit while waiting (not running) changes nothing
    compare(Model.stepExit(ok.swap, 0, 0, 12000).swap, ok.swap)
    compare(Model.stepExit(null, 0, 0, 12000).swap, null)
    // the last step: done, flash the label, no swap left
    var last = { steps: r.swap.steps, index: 1, phase: "run", since: 0, failed: "", ran: 1, label: "switch to inkling-mini" }
    var done = Model.stepExit(last, 0, 0, 13000)
    compare(done.swap, null)
    compare(done.flash, "switch to inkling-mini")
    // E-08: a failure after step 1 lists what was already done
    var late = Model.stepExit(last, 1, 0, 13000)
    var text = Model.failureText(late.swap)
    verify(text.indexOf("Nothing else was changed") < 0, text)
    verify(text.indexOf("stop the server on 8080") >= 0, text)
  }

  function test_swap_tick() {
    var r = Model.startSwap(qwenOn(), { action: "load", port: 9931, model: "inkling-mini" }, {}, 10000, 9000, 4000)
    var waiting = Model.stepExit(r.swap, 0, 0, 11000).swap
    var T = Model.SWAP_TIMEOUT_MS
    // still running on 8080: wait
    var w = Model.swapTick(waiting, qwenOn(), {}, 12000, T)
    compare(w.run, null)
    compare(w.swap.phase, "wait")
    // released: the final step is re-planned on this poll and runs
    var adv = Model.swapTick(waiting, allOff(), {}, 12000, T)
    compare(adv.run, { action: "load", port: 9931, model: "inkling-mini" })
    compare(adv.swap.index, 1)
    compare(adv.swap.phase, "run")
    compare(adv.swap.since, 12000)
    // E-04 / S-03: another model took the GPU meanwhile: fail, run nothing
    var other = Model.validate(raw([off8080(), router(9931, [m("inkling-mini", "unloaded"), m("other", "loaded")])]))
    var took = Model.swapTick(waiting, other, {}, 12000, T)
    compare(took.run, null)
    verify(took.swap.failed.indexOf("another model took the GPU") >= 0, took.swap.failed)
    // E-04 with an unknown third port at the final step: fail, run nothing
    var unk = Model.validate(raw([off8080(), router(9931, [m("inkling-mini", "unloaded")]),
                                  single(8082, { server: "skipped", role: null, props: null, slots: null })]))
    var u = Model.swapTick(waiting, unk, {}, 12000, T)
    compare(u.run, null)
    verify(u.swap.failed !== "", "unknown port at the final step fails the switch")
    // the release does not show in time
    var late = Model.swapTick(waiting, qwenOn(), {}, 11000 + T + 1, T)
    compare(late.run, null)
    verify(late.swap.failed.indexOf("timed out") >= 0, late.swap.failed)
    // E-11: the command itself never reports back
    var hung = Model.swapTick(r.swap, qwenOn(), {}, 10000 + T + 1, T)
    compare(hung.run, null)
    verify(hung.swap.failed !== "", "run phase times out")
    var busy = Model.swapTick(r.swap, qwenOn(), {}, 10000 + T - 1, T)
    compare(busy.swap, r.swap)
    compare(busy.run, null)
    // nothing to do for no swap or a failed one
    compare(Model.swapTick(null, qwenOn(), {}, 0, T).swap, null)
    compare(Model.swapTick(late.swap, allOff(), {}, 0, T).swap, late.swap)
  }

  function test_helper_env() {
    // S-09: helpers start from a cleared environment with only what they need
    var host = { HOME: "/home/u", PATH: "/usr/bin", XDG_RUNTIME_DIR: "/run/user/1000",
                 DBUS_SESSION_BUS_ADDRESS: "unix:path=/run/user/1000/bus", WAYLAND_DISPLAY: "wayland-1",
                 BASH_ENV: "/tmp/evil", ENV: "/tmp/evil", LD_PRELOAD: "/tmp/x.so", LANG: 7 }
    var env = Model.helperEnv(function(k) { return host[k] })
    compare(env.HOME, "/home/u")
    compare(env.PATH, "/usr/bin")
    compare(env.XDG_RUNTIME_DIR, "/run/user/1000")
    compare(env.DBUS_SESSION_BUS_ADDRESS, "unix:path=/run/user/1000/bus")
    compare(env.WAYLAND_DISPLAY, "wayland-1")
    compare(env.BASH_ENV, undefined)
    compare(env.ENV, undefined)
    compare(env.LD_PRELOAD, undefined)
    compare(env.LANG, undefined, "non-string value dropped")
    compare(Model.helperEnv(function(k) { return undefined }).PATH, "/usr/bin", "fixed PATH when unset")
  }

  function test_unknown_port_display() {
    // E-03/E-05: shown as unknown in the bar text and tooltip, not as busy or a second model
    var info = Model.validate(raw([off8080(), router(9931, [], { server: "skipped", role: null, models: null,
                                                                 modelsState: "unavailable", modelsTotal: null })]))
    var s = Model.summary(info, {}, null)
    compare(s.text, "?")
    compare(s.active, false)
    var lines = Model.tooltipLines(info, {}, null).join("\n")
    verify(lines.indexOf(Model.stateLabel("skipped")) >= 0, lines)
    verify(lines.indexOf("busy") < 0, lines)
    var listUnknown = Model.validate(raw([off8080(), router(9931, [], { modelsState: "unavailable", modelsTotal: null })]))
    var l2 = Model.tooltipLines(listUnknown, {}, null).join("\n")
    verify(l2.indexOf("no model loaded") < 0, l2)
    verify(l2.indexOf("unknown") >= 0, l2)
    verify(Model.gpuLine(listUnknown, {}).indexOf("unknown") >= 0, Model.gpuLine(listUnknown, {}))
    compare(Model.gpuLine(allOff(), {}), "no model in GPU memory")
  }

  function test_plan_blocked_when_holder_cannot_be_stopped() {
    var info = Model.validate(raw([single(8080, { unitState: "inactive", owner: "", ownerSeen: true }),
                                   router(9931, [m("inkling-mini", "unloaded")])]))
    var p = Model.plan(info, { action: "load", port: 9931, model: "inkling-mini" }, {})
    verify(p.blocked !== "", "a server started outside the widget blocks the switch")
    compare(p.steps.length, 0)
  }

  function test_plan_nothing_to_do_and_bad_targets() {
    var info = Model.validate(raw([router(9931, [m("inkling-mini", "loaded")])]))
    compare(Model.plan(info, { action: "load", port: 9931, model: "inkling-mini" }, {}).steps.length, 0)
    compare(Model.plan(info, { action: "load", port: 9931, model: "<b>" }, {}).blocked, "invalid target")
    compare(Model.plan(info, { action: "rm", port: 9931 }, {}).blocked, "invalid target")
    compare(Model.plan(info, { action: "load", port: 1234, model: "x" }, {}).blocked, "invalid target")
    compare(Model.plan(null, { action: "start", port: 9931 }, {}).blocked, "no status yet")
  }

  // ---- swap guard: waiting for a release step ----
  function test_step_done() {
    var loaded = Model.validate(raw([single(8080), router(9931, [m("inkling-mini", "loaded")])]))
    var unloaded = Model.validate(raw([single(8080, { server: "off", unitState: "inactive", slots: null, props: null }),
                                       router(9931, [m("inkling-mini", "unloaded")])]))
    var unload = { action: "unload", port: 9931, model: "inkling-mini" }
    var stop = { action: "stop", port: 8080, model: "" }
    compare(Model.stepDone(loaded, unload), false)
    compare(Model.stepDone(unloaded, unload), true)
    compare(Model.stepDone(loaded, stop), false)
    compare(Model.stepDone(unloaded, stop), true)
    var deactivating = Model.validate(raw([single(8080, { server: "off", unitState: "deactivating", slots: null })]))
    compare(Model.stepDone(deactivating, stop), false)
  }

  function test_swap_next() {
    var steps = [{ action: "unload", port: 9931, model: "inkling-mini" }, { action: "start", port: 8080, model: "" }]
    var loaded = Model.validate(raw([router(9931, [m("inkling-mini", "loaded")])]))
    var gone = Model.validate(raw([router(9931, [m("inkling-mini", "unloaded")])]))
    var swap = { steps: steps, index: 0, phase: "wait", since: 1000, failed: "" }
    compare(Model.swapNext(swap, loaded, 2000, 60000), "wait")
    compare(Model.swapNext(swap, gone, 2000, 60000), "advance")
    compare(Model.swapNext(swap, loaded, 62001, 60000), "fail")
    // E-11 (pin change): the run phase times out like the wait phase
    compare(Model.swapNext({ steps: steps, index: 0, phase: "run", since: 0, failed: "" }, gone, 50000, 60000), "busy")
    compare(Model.swapNext({ steps: steps, index: 0, phase: "run", since: 0, failed: "" }, gone, 60001, 60000), "fail")
    // T-07: the real timeout constant, and a step whose port vanished never counts as done
    var T = Model.SWAP_TIMEOUT_MS
    compare(Model.swapNext(swap, loaded, 1000 + T, T), "wait")
    compare(Model.swapNext(swap, loaded, 1001 + T, T), "fail")
    compare(Model.swapNext(swap, Model.validate(raw([single(8080)])), 2000, T), "wait")
    compare(Model.swapNext(null, gone, 0, 60000), "idle")
    compare(Model.swapNext({ steps: steps, index: 1, phase: "wait", since: 0, failed: "x" }, gone, 0, 60000), "idle")
  }

  // ---- bar summary ----
  function test_summary_priority() {
    var idle = Model.validate(raw([single(8080), router(9931, [m("inkling-mini", "unloaded")])]))
    compare(Model.summary(idle, {}, null).text, "qwen4")
    compare(Model.summary(idle, {}, null).active, false)
    var gen = Model.validate(raw([single(8080, { slots: [{ id: 0, task: 3, processing: true, n_decoded: 9 }] })]))
    compare(Model.summary(gen, { "8080": 31.5 }, null).text, "qwen4 32 t/s")
    var loading = Model.validate(raw([single(8080, { server: "off", unitState: "inactive", slots: null, props: null }),
                                      router(9931, [m("inkling-mini", "loading")])]))
    compare(Model.summary(loading, {}, null).text, "inkling-mini loading")
    var off = Model.validate(raw([single(8080, { server: "off", unitState: "inactive", slots: null, props: null })]))
    compare(Model.summary(off, {}, null).text, "")
    var two = Model.validate(raw([single(8080), router(9931, [m("inkling-mini", "loaded")])]))
    compare(Model.summary(two, {}, null).active, true)
    compare(Model.summary(two, {}, null).text, "qwen4 +1")
    compare(Model.summary(Model.validate({ error: "x" }), {}, null).text, "?")
    var swap = { steps: [{ action: "stop", port: 8080, model: "" }, { action: "load", port: 9931, model: "inkling-mini" }],
                 index: 0, phase: "wait", since: 0, failed: "" }
    compare(Model.summary(idle, {}, swap).text, "switching")
    compare(Model.summary(idle, {}, { steps: swap.steps, index: 0, phase: "wait", since: 0, failed: "timeout" }).text,
            "switch failed")
  }

  function test_tooltip_lines() {
    var info = Model.validate(raw([single(8080), router(9931, [m("inkling-mini", "unloaded")])]))
    var lines = Model.tooltipLines(info, {}, null)
    verify(lines.length >= 3)
    verify(lines[1].indexOf("8080") >= 0 && lines[1].indexOf("qwen4") >= 0, lines[1])
    verify(lines[2].indexOf("9931") >= 0 && lines[2].indexOf("router") >= 0, lines[2])
  }

  // ---- live rates, per instance ----
  function test_update_rates() {
    var a = Model.validate(raw([single(8080, { slots: [{ id: 0, task: 3, processing: true, n_decoded: 10 }] })]))
    var b = Model.validate(raw([single(8080, { slots: [{ id: 0, task: 3, processing: true, n_decoded: 40 }] })]))
    var r1 = Model.updateRates({}, {}, a, 1000)
    compare(r1.rates["8080"], undefined)
    var r2 = Model.updateRates(r1.samples, r1.rates, b, 2000)
    compare(r2.rates["8080"], 30)
    var idle = Model.validate(raw([single(8080)]))
    var r3 = Model.updateRates(r2.samples, r2.rates, idle, 3000)
    compare(r3.rates["8080"], undefined)
  }

  function test_update_rates_edges() {
    // T-08: zero time delta, counter reset, task change, two instances
    function gen(task, n) { return single(8080, { slots: [{ id: 0, task: task, processing: true, n_decoded: n }] }) }
    var a = Model.validate(raw([gen(3, 10)]))
    var b = Model.validate(raw([gen(3, 40)]))
    var r1 = Model.updateRates({}, {}, a, 1000)
    var r2 = Model.updateRates(r1.samples, r1.rates, b, 2000)
    compare(r2.rates["8080"], 30)
    compare(Model.updateRates(r1.samples, r1.rates, b, 1000).rates["8080"], undefined, "zero delta: no rate")
    var reset = Model.updateRates(r2.samples, r2.rates, Model.validate(raw([gen(3, 5)])), 3000)
    compare(reset.rates["8080"], 30, "counter went back: keep the last rate")
    compare(reset.samples["8080"].decoded, 5)
    var task = Model.updateRates(r2.samples, r2.rates, Model.validate(raw([gen(4, 100)])), 3000)
    compare(task.rates["8080"], 30, "new task: keep the last rate, new sample")
    compare(task.samples["8080"].task, 4)
    var two1 = Model.validate(raw([gen(3, 10), router(9931, [m("inkling-mini", "loaded",
      { slots: [{ id: 0, task: 7, processing: true, n_decoded: 100 }] })])]))
    var two2 = Model.validate(raw([gen(3, 20), router(9931, [m("inkling-mini", "loaded",
      { slots: [{ id: 0, task: 7, processing: true, n_decoded: 150 }] })])]))
    var t1 = Model.updateRates({}, {}, two1, 1000)
    var t2 = Model.updateRates(t1.samples, t1.rates, two2, 2000)
    compare(t2.rates["8080"], 10)
    compare(t2.rates["9931/inkling-mini"], 50)
  }

  // ---- demo fixtures go through the same validation and start nothing ----
  function test_demo_fixtures() {
    var names = ["off", "qwen4-idle", "qwen4-generating", "inkling-loading", "inkling-idle", "switching",
                 "two-models", "helper-error", "unknown-port", "plan-blocked", "switch-failed"]
    for (var i = 0; i < names.length; i++) {
      var d = Model.demo(names[i])
      verify(d !== null, names[i])
      verify(Model.validate(d.raw) !== null)
    }
    compare(Model.summary(Model.validate(Model.demo("unknown-port").raw), {}, null).text, "?")
    var blocked = Model.demo("plan-blocked")
    verify(blocked.flash !== "", "the blocked demo carries the refusal")
    compare(blocked.flash, Model.plan(Model.validate(blocked.raw), { action: "start", port: 8080 }, {}).blocked)
    var failed = Model.demo("switch-failed")
    compare(Model.summary(Model.validate(failed.raw), {}, failed.swap).text, "switch failed")
    verify(Model.failureText(failed.swap).indexOf("Nothing else was changed") < 0)
    compare(Model.demo("nope"), null)
    compare(Model.demo("__proto__"), null)
    compare(Model.summary(Model.validate(Model.demo("two-models").raw), {}, null).active, true)
  }

  // ---- snippets(): copy-ready text never carries an unchecked model name ----
  function test_snippets_reject_bad_model_names() {
    var s = Model.snippets("http://127.0.0.1:8080", "x\"; rm -rf ~; echo \"")
    verify(s.curl.indexOf("rm -rf") < 0, "bad model name replaced")
    verify(s.typescript.indexOf("\"local\"") >= 0)
    var ok = Model.snippets("http://127.0.0.1:9931", "org/tiny-GGUF:Q4_K_M")
    compare(ok.url, "http://127.0.0.1:9931/v1")
    verify(ok.openaiEnv.indexOf("OPENAI_MODEL=org/tiny-GGUF:Q4_K_M") >= 0)
  }

  // ---- formatting ----
  function test_formatting() {
    compare(Model.fmtInt(65536), "65,536")
    compare(Model.fmtInt(null), "–")
    compare(Model.fmtRate(7.25), "7.3")
    compare(Model.fmtRate(31.5), "32")
    compare(Model.fmtRate(0), "–")
    compare(Model.clampInt("8080", 1, 65535, 1), 8080)
    compare(Model.clampInt("abc", 1, 65535, 8080), 8080)
    compare(Model.clampInt(99999, 1, 65535, 8080), 65535)
    compare(Model.shortName("org/tiny-GGUF:Q4_K_M"), "tiny-GGUF:Q4_K_M")
    compare(Model.shortName("x".repeat(40)).length, 16)
  }

  // ---- the chip that loads or starts while another model holds the GPU (owner 2026-12-05) ----
  function test_chip_label_names_the_verb_and_what_is_replaced() {
    // qwen4 runs, Inkling is not loaded: the chip still says "load", and names what it replaces
    var info = Model.validate(raw([single(8080), router(9931, [m("inkling-mini", "unloaded")])]))
    var p = Model.plan(info, { action: "load", port: 9931, model: "inkling-mini" }, {})
    compare(p.switching, true)
    compare(p.frees, ["qwen4"])
    compare(Model.chipLabel(p, "load"), "load · replaces qwen4")
    // a holder without a name is named by its port
    var anon = Model.validate(raw([single(8080, { props: null }), router(9931, [m("inkling-mini", "unloaded")])]))
    var pa = Model.plan(anon, { action: "load", port: 9931, model: "inkling-mini" }, {})
    compare(Model.chipLabel(pa, "load"), "load · replaces port 8080")
    // nothing to replace, a refused plan, and no plan at all: the plain verb
    var free = Model.validate(raw([off8080(), router(9931, [m("inkling-mini", "unloaded")])]))
    var pf = Model.plan(free, { action: "load", port: 9931, model: "inkling-mini" }, {})
    compare(pf.frees, [])
    compare(Model.chipLabel(pf, "load"), "load")
    compare(Model.chipLabel(null, "start"), "start")
    compare(Model.chipLabel({ switching: true }, "load"), "load · switch", "a switch that names nothing still says so")
  }

  // ---- the panel's Repeaters must read the validated objects, not modelData ----
  // A Repeater hands its delegate a copy of each element, and in the copy a nested array is a Qt
  // sequence: Array.isArray() is false for it, so the guard would read a complete model list as
  // "did not answer" (seen live on 2026-12-05). The delegates therefore index the original.
  property var copyInfo: Model.validate(raw([single(8080), router(9931, [m("inkling-mini", "unloaded")])]))

  Repeater {
    id: copyRep
    model: copyInfo.servers
    Item {
      required property var modelData
      required property int index
    }
  }

  // PR 5 review R2-1 (2026-12-10): restarting a router may load its startup models, so it is
  // refused while a model on another port holds the GPU or another port's state is not known.
  // A single server's restart reloads only the model it already holds.
  function test_restart_blocked() {
    var held = Model.validate(raw([single(8080), router(9931, [m("inkling-mini", "unloaded")])]))
    var why = Model.restartBlocked(held, 9931, {})
    verify(why.indexOf("port 8080") >= 0 && why.indexOf("Nothing was changed") >= 0, why)
    compare(Model.restartBlocked(held, 8080, {}), "", "a single server's restart")
    var own = Model.validate(raw([off8080(), router(9931, [m("inkling-mini", "loaded")])]))
    compare(Model.restartBlocked(own, 9931, {}), "", "the router's own models go with the restart")
    var otherRouter = Model.validate(raw([router(9931, [m("a", "unloaded")]), router(9940, [m("b", "sleeping")])]))
    verify(Model.restartBlocked(otherRouter, 9931, {}).indexOf("port 9940") >= 0, "a sleeping model elsewhere holds")
    var unknownOther = Model.validate(raw([single(8080, { server: "timeout", role: null }),
                                           router(9931, [m("a", "unloaded")])]))
    verify(Model.restartBlocked(unknownOther, 9931, {}).indexOf("Port 8080") >= 0, "another port not known")
    var ownListOdd = Model.validate(raw([off8080(), router(9931, [m("a", "hibernating")])]))
    compare(Model.restartBlocked(ownListOdd, 9931, {}), "", "the router's own unknown list does not block its restart")
    compare(Model.restartBlocked(null, 9931, {}), "no status yet")
    compare(Model.restartBlocked(held, 1234, {}), "invalid target")
    // like a start, a router's restart is decided on a fresh status only
    var stale = "The status is not fresh; checking again. Click once more in a moment."
    compare(Model.restartBlocked(own, 9931, {}, 100000, 50000, 10000), stale, "old status")
    compare(Model.restartBlocked(own, 9931, {}, 100000, 0, 10000), stale, "no full answer yet")
    compare(Model.restartBlocked(own, 9931, {}, 100000, 95000, 10000), "", "fresh status")
    // PR 6 code review CR-1: a transient unit's restart runs the current serverProgram, which may
    // start another model or a router, so it is decided like a router's (fresh status included)
    compare(Model.restartBlocked(held, 8080, {}, 100000, 50000, 10000), stale, "a transient restart needs a fresh status")
  }

  function test_restart_blocked_transient() {
    var other = Model.validate(raw([single(9942), router(9943, [m("inkling-mini", "loaded")])]))
    var why = Model.restartBlocked(other, 9942, {})
    verify(why.indexOf("port 9943") >= 0 && why.indexOf("serverProgram") >= 0
           && why.indexOf("Nothing was changed") >= 0, why)
    var alone = Model.validate(raw([single(9942), router(9943, [m("inkling-mini", "unloaded")])]))
    compare(Model.restartBlocked(alone, 9942, {}), "", "nothing else holds the GPU")
    compare(Model.restartBlocked(alone, 9942, {}, 100000, 95000, 10000), "", "fresh status")
  }

  // Review finding 6 (2026-12-10): only a full answer carries a GPU sample; any other answer clears
  // it, so a panel reopened after bar polls never shows an old reading
  function test_gpu_after_an_answer() {
    var g = { name: "GPU", mem_used_mib: 1, mem_total_mib: 2, util_pct: 0, temp_c: 40, power_w: 5 }
    var full = Model.validate({ v: 3, mode: "full", servers: [], gpu: g })
    compare(Model.gpuAfter(full), full.gpu)
    verify(full.gpu !== null, "a full answer keeps its sample")
    compare(Model.gpuAfter(Model.validate({ v: 3, mode: "bar", servers: [], gpu: g })), null, "a bar answer clears it")
    compare(Model.gpuAfter(Model.validate({ error: "helper output too large" })), null, "an error clears it")
    compare(Model.gpuAfter(null), null)
  }

  // Review finding 7 (2026-12-10): every router model that holds the GPU can be unloaded, a
  // sleeping one included; a single server or a model that holds nothing cannot
  function test_can_unload() {
    var ins = Model.instances(Model.validate(raw([single(8080), router(9931, [m("a", "loaded"), m("b", "loading"),
                                                   m("c", "sleeping"), m("d", "unloaded"), m("e", "downloading"),
                                                   m("f", "hibernating")])])), {})
    var got = {}
    for (var i = 0; i < ins.length; i++) got[ins[i].key] = Model.canUnload(ins[i])
    compare(got, { "8080": false, "9931/a": true, "9931/b": true, "9931/c": true, "9931/d": false,
                   "9931/e": false, "9931/f": false })
    compare(Model.canUnload(null), false)
    compare(Model.canUnload({ kind: "router", entry: null }), false)
  }

  // Review finding 8 (2026-12-10): clearing demo clears the fixture state instead of keeping it
  function test_demo_state() {
    var on = Model.demoState("two-models")
    verify(on.info.servers.length === 2 && on.gpu !== null, "a fixture brings its state")
    compare(on.flash, "")
    var off = Model.demoState("")
    compare(off, { info: null, gpu: null, rates: {}, samples: {}, roles: {}, swap: null, flash: "", updatedAt: "",
                   selected: "", infoAt: 0 })
    compare([on.selected, on.infoAt], ["", 0], "PR 5 review R2-7: a fixture starts with nothing selected")
    compare(Model.demoState("no-such-fixture").info.error, "helper output too large", "unknown name: the helper-error look")
    compare(Model.demoState("plan-blocked").flash === "", false, "the plan-blocked fixture says why")
  }

  // Review finding 9 (2026-12-10): the plugin folder as a path. Qt hands it over as a URL in which
  // a "%" in a folder name is encoded as %25 (seen with Qt 6.12.1), so the path is decoded.
  function test_local_path() {
    compare(Model.localPath("file:///tmp/a b é%2541/"), "/tmp/a b é%41")
    compare(Model.localPath("file:///tmp/a%20b/"), "/tmp/a b")
    compare(Model.localPath("file:///home/u/.config/omarchy/plugins/io.github.miloscvetkovicdev.motri"),
            "/home/u/.config/omarchy/plugins/io.github.miloscvetkovicdev.motri")
    // PR 5 review R2-8: the root and a path that starts with "//" (a host in disguise) are refused
    compare(Model.localPath("file:///"), "")
    compare(Model.localPath("file:////host/share/"), "")
    compare(Model.localPath("file:///tmp/%E0%A4%A/"), "", "malformed escape")
    compare(Model.localPath("file:///tmp/a%0Ab/"), "", "a control character")
    compare(Model.localPath("qrc:/plugin/"), "", "not a local file")
    compare(Model.localPath("file://host/share/"), "", "a remote host")
    compare(Model.localPath(""), "")
    compare(Model.localPath(null), "")
  }

  // Review finding 5 (2026-12-10): each poll builds new arrays. A Repeater whose model is an array
  // rebuilds every delegate when it gets a new one; a count that did not change keeps them.
  property var rows: [{ n: 1 }, { n: 2 }]
  Repeater { id: arrayRep; model: rows; Item {} }
  Repeater { id: countRep; model: rows.length; Item {} }

  function test_repeater_count_model_keeps_delegates() {
    var byArray = arrayRep.itemAt(0), byCount = countRep.itemAt(0)
    verify(byArray !== null && byCount !== null)
    rows = [{ n: 3 }, { n: 4 }]
    verify(arrayRep.itemAt(0) !== byArray, "a new array rebuilds the delegates")
    verify(countRep.itemAt(0) === byCount, "the same count keeps them")
    rows = [{ n: 5 }]
    compare(countRep.count, 1, "a different count still follows")
  }

  function test_repeater_delegates_index_the_original() {
    var d = copyRep.itemAt(1)
    verify(d !== null, "the router's delegate exists")
    compare(d.modelData.port, 9931, "scalars survive the copy")
    compare(Model.unknownWhy(copyInfo.servers[d.index], {}), "", "the original read through the index is known")
    compare(Model.plan(copyInfo, { action: "load", port: 9931, model: "inkling-mini" }, {}).blocked, "")
  }
}
