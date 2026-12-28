// Execute the phone page's actual script and inline button handlers. No listener,
// browser, native host or network access is needed.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { setImmediate as settle } from "node:timers/promises";
import { createContext, runInContext } from "node:vm";

const swift = readFileSync(new URL("../../Talos/RemoteServer.swift", import.meta.url), "utf8");
const html = swift.match(/private var page: String\s*\{\s*"""([\s\S]*?)"""/)[1];
const script = html.match(/<script>([\s\S]*?)<\/script>/)[1];
// Swift turns each escaped backslash into one literal backslash. Fail if the
// page starts using other Swift escapes or interpolation in the script.
assert.ok(!script.replaceAll("\\\\", "").includes("\\"), "Unexpected Swift escape in phone script");
const js = script.replaceAll("\\\\", "\\");
const buttons = Object.fromEntries(Array.from(
  html.matchAll(/<button[^>]*onclick="([^"]+)"[^>]*>([^<]+)<\/button>/g),
  ([, handler, label]) => [label, handler]
));

function reply(status, data = { ok: true }) {
  return new Response(JSON.stringify(data), { status });
}

function phone(respond, hash = "#token=fragment", search = "?token=legacy") {
  const requests = [];
  const elements = Object.fromEntries(Array.from(html.matchAll(/ id="([^"]+)"/g),
    ([, id]) => [id, { disabled: false, textContent: "", value: "" }]));
  let poll;
  const scope = createContext({
    document: { getElementById: id => elements[id] },
    location: { hash, search }, URLSearchParams,
    setInterval(fn, delay) {
      assert.ok(delay > 0);
      poll = fn;
    },
    async fetch(path, options) {
      requests.push({ path, ...options });
      return respond(path);
    }
  });
  runInContext(js, scope, { filename: "RemoteServer.swift:phone" });
  return {
    requests, poll, input: elements.text, status: elements.status,
    click(label) {
      assert.ok(buttons[label], "Missing phone control " + label);
      return runInContext(buttons[label], scope);
    }
  };
}

test("phone uses fragment token over legacy query and polls status as plain text", async () => {
  const state = { project: "<b>project</b>", model: "local", streaming: true, queue: 2, context: "25%" };
  const ui = phone(() => reply(200, state));
  await settle();
  assert.equal(ui.status.textContent, "<b>project</b>\nlocal\nState: Working\nQueue: 2\n25%");
  state.streaming = false;
  state.queue = 0;
  await ui.poll();
  assert.match(ui.status.textContent, /State: Idle\nQueue: 0/);
  assert.equal(ui.requests.length, 2);
  for (const request of ui.requests) {
    assert.equal(request.method, "GET");
    assert.equal(request.path, "/api/status");
    assert.equal(request.headers.Authorization, "Bearer fragment");
    assert.equal(request.body, undefined);
  }
  const legacy = phone(() => reply(401), "");
  await settle();
  assert.equal(legacy.requests[0].headers.Authorization, "Bearer legacy");
  assert.match(legacy.status.textContent, /Invalid token/);
});

test("phone ignores blank messages and duplicate sends until the exact draft is accepted", async () => {
  let complete;
  const pending = new Promise(resolve => { complete = resolve; });
  const ui = phone(path => path === "/api/send" ? pending : reply(200, {}));
  await settle();
  ui.input.value = "  \n ";
  await ui.click("Send");
  assert.equal(ui.requests.length, 1);
  const draft = '  café 🌱\n"quoted" \\ end  ';
  ui.input.value = draft;
  const sending = ui.click("Send");
  ui.click("Send");
  assert.equal(ui.input.disabled, true);
  assert.equal(ui.input.value, draft);
  assert.equal(ui.requests.length, 2);
  const request = ui.requests[1];
  assert.equal(request.path, "/api/send");
  assert.equal(request.method, "POST");
  assert.equal(request.headers.Authorization, "Bearer fragment");
  assert.equal(request.headers["Content-Type"], "application/json");
  assert.deepEqual(JSON.parse(request.body), { text: draft });
  complete(reply(202));
  await sending;
  assert.equal(ui.input.disabled, false);
  assert.equal(ui.input.value, "");
  assert.deepEqual(ui.requests.map(r => r.path), ["/api/status", "/api/send", "/api/status"]);
});

for (const [reason, failure, message] of [
  ["rejection", () => reply(409, { error: "not accepted" }), /not accepted/i],
  ["expired token", () => reply(401), /Invalid token/],
  ["server failure", () => reply(503), /503/],
  ["disconnect", () => { throw new Error("Offline"); }, /Offline/],
  ["invalid JSON", () => new Response("{"), /JSON|parse/i]
]) {
  test("phone preserves a retryable draft after " + reason, async () => {
    let attempts = 0;
    const ui = phone(path => {
      if (path === "/api/send") return ++attempts === 1 ? failure() : reply(202);
      return reply(200, {});
    });
    await settle();
    ui.input.value = "Try again";
    await ui.click("Send");
    assert.equal(ui.input.value, "Try again");
    assert.equal(ui.input.disabled, false);
    assert.match(ui.status.textContent, message);
    await ui.click("Send");
    assert.equal(attempts, 2);
    assert.equal(ui.input.value, "");
  });
}

test("stop and compact POST without sending or discarding the draft", async () => {
  const ui = phone(() => reply(200));
  await settle();
  ui.input.value = "Unsent";
  for (const label of ["Stop", "Compact"]) {
    ui.click(label);
    await settle();
    const [action, refresh] = ui.requests.slice(-2);
    assert.equal(action.method, "POST");
    assert.equal(action.path, "/api/" + label.toLowerCase());
    assert.equal(action.headers.Authorization, "Bearer fragment");
    assert.equal(action.body, undefined);
    assert.equal(refresh.path, "/api/status");
    assert.equal(ui.input.value, "Unsent");
  }
});

test("a delayed startup status cannot hide a newer send rejection", async () => {
  let publish;
  const startup = new Promise(resolve => { publish = resolve; });
  const ui = phone(path => path === "/api/status" ? startup : reply(409));
  ui.input.value = "Keep this draft";
  await ui.click("Send");
  assert.match(ui.status.textContent, /not accepted/i);
  publish(reply(200, { queue: 4 }));
  await settle();
  assert.match(ui.status.textContent, /not accepted/i);
  assert.equal(ui.input.value, "Keep this draft");
});

test("out-of-order status successes and errors cannot replace the newest queue count", async () => {
  const pending = [];
  const ui = phone(() => new Promise(resolve => pending.push(resolve)));
  const second = ui.poll();
  const newest = ui.poll();
  assert.equal(pending.length, 3);
  pending[2](reply(200, { queue: 9 }));
  await newest;
  assert.match(ui.status.textContent, /Queue: 9/);
  pending[1](reply(200, { queue: 1 }));
  await second;
  assert.match(ui.status.textContent, /Queue: 9/);
  pending[0](reply(503));
  await settle();
  assert.match(ui.status.textContent, /Queue: 9/);
});

test("a slow status update still renders when the next poll is pending", async () => {
  const pending = [];
  const ui = phone(() => new Promise(resolve => pending.push(resolve)));
  const second = ui.poll();
  pending[0](reply(200, { queue: 3 }));
  await settle();
  assert.match(ui.status.textContent, /Queue: 3/);
  pending[1](reply(200, { queue: 2 }));
  await second;
  assert.match(ui.status.textContent, /Queue: 2/);
});
