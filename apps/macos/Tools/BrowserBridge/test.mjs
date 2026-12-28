// Exercise the shipped extension, installer and host without Chrome or a user profile.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { chmodSync, mkdtempSync, readFileSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { createContext, runInContext, runInNewContext } from "node:vm";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const binary = resolve(process.env.TALOS_NATIVE_HOST_BIN || join(root, ".build/Build/Products/Debug/TalosNativeHost"));
const resources = process.env.TALOS_EXTENSION_DIR || join(root, "Extension/talos-browser");
const source = name => readFileSync(join(resources, name), "utf8");
const manifest = JSON.parse(source("manifest.json"));
const host = "app.talos.native";

function frame(request) {
  const data = Buffer.from(JSON.stringify(request));
  const header = Buffer.alloc(4);
  header.writeUInt32LE(data.length);
  return Buffer.concat([header, data]);
}

function install(t) {
  const home = mkdtempSync(join(tmpdir(), "Talos bridge "));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const env = { PATH: "/usr/bin:/bin", HOME: home, CFFIXED_USER_HOME: home };
  if (process.env.LLVM_PROFILE_FILE) env.LLVM_PROFILE_FILE = process.env.LLVM_PROFILE_FILE;
  function run(path, args, input) {
    const result = spawnSync(path, args, { cwd: home, env, input, timeout: 15000, maxBuffer: 6000000 });
    if (result.error) throw result.error;
    assert.equal(result.status, 0, result.stderr.toString());
    return result.stdout;
  }

  run("/bin/bash", [join(root, "scripts/install-native-host.sh"), binary]);
  const support = join(home, "Library/Application Support");
  const registration = JSON.parse(readFileSync(join(support, "Google/Chrome/NativeMessagingHosts", host + ".json")));
  const hash = createHash("sha256").update(Buffer.from(manifest.key, "base64")).digest().subarray(0, 16);
  const id = Array.from(hash, byte => String.fromCharCode(97 + (byte >> 4), 97 + (byte & 15))).join("");
  const origin = "chrome-extension://" + id + "/";
  assert.deepEqual(registration.allowed_origins, [origin]);
  assert.equal(registration.name, host);
  assert.equal(registration.type, "stdio");
  assert.equal(registration.path, join(support, "Talos/bin/TalosNativeHost"));

  function exchange(input) {
    const bytes = run(registration.path, [origin], input);
    const replies = [];
    for (let offset = 0; offset < bytes.length;) {
      const length = bytes.readUInt32LE(offset);
      offset += 4;
      assert.ok(length > 0 && length <= 1024 * 1024, "Invalid native reply length " + length);
      assert.ok(offset + length <= bytes.length, "Truncated native reply");
      replies.push(JSON.parse(bytes.subarray(offset, offset + length)));
      offset += length;
    }
    return replies;
  }
  function send(request) {
    // Launch Services is intentionally outside this fixture.
    assert.ok(["ping", "context", "page", "unknown"].includes(request.action));
    const replies = exchange(frame(request));
    assert.equal(replies.length, 1);
    return replies[0];
  }
  return { exchange, send, file: join(support, "Talos/browser/page-context.json") };
}

test("installer pins the extension and native framing supports multiple UTF-8 requests", t => {
  const { exchange, send, file } = install(t);
  const params = { url: "https://example.invalid/", title: "食🍎", text: "Café", selection: "é" };
  const replies = exchange(Buffer.concat([
    { action: "context" }, { action: "page", params }, { action: "unknown" }, { action: "ping" }
  ].map(frame)));
  assert.deepEqual(replies.map(r => r.ok), [false, true, false, true]);
  assert.equal(replies[3].app, "Talos");
  assert.equal(statSync(dirname(file)).mode & 0o777, 0o700);
  const saved = JSON.parse(readFileSync(file));
  assert.ok(Number.isFinite(Date.parse(saved.savedAt)));
  assert.deepEqual(saved, { ...params, savedAt: saved.savedAt });
  assert.deepEqual(send({ action: "context" }), { ...saved, ok: true });
});

test("existing snapshots are kept private and the helper refuses linked files", t => {
  const { send, file } = install(t);
  const save = () => send({ action: "page", params: { url: "https://example.invalid/" } });
  assert.equal(save().ok, true);
  chmodSync(dirname(file), 0o755);
  assert.equal(save().ok, true);
  assert.equal(statSync(dirname(file)).mode & 0o777, 0o700);
  rmSync(file);
  writeFileSync(file + ".other", "{}");
  symlinkSync(file + ".other", file);
  assert.equal(send({ action: "context" }).ok, false);
});

test("incomplete, oversized and malformed frames terminate without a reply", t => {
  const { exchange } = install(t);
  const oversized = Buffer.alloc(4);
  oversized.writeUInt32LE(5000001);
  for (const bytes of [Buffer.alloc(2), Buffer.alloc(4), oversized,
    frame({ action: "ping" }).subarray(0, -1), Buffer.from([1, 0, 0, 0, 123])]) {
    assert.deepEqual(exchange(bytes), []);
  }
});

test("invalid and oversized saves preserve the last usable page", t => {
  const { send } = install(t);
  const url = "https://example.invalid/";
  assert.equal(send({ action: "page", params: { url } }).ok, true);
  for (const params of [{}, { url: "   " }, { url, title: "x".repeat(1100000) }]) {
    assert.equal(send({ action: "page", params }).ok, false);
    assert.equal(send({ action: "context" }).url, url);
  }
});

test("legacy oversized files and oversized errors cannot exceed Chrome's reply limit", t => {
  const { exchange, send, file } = install(t);
  const title = "x".repeat(1100000);
  assert.equal(send({ action: "page", params: { url: "https://example.invalid/" } }).ok, true);
  writeFileSync(file, JSON.stringify({ title }));
  assert.equal(send({ action: "context" }).ok, false);
  const replies = exchange(frame({ action: title }));
  assert.equal(replies.length, 1);
  assert.equal(replies[0].ok, false);
});

// Simulate only the APIs used by the extension. Run the injected function in a
// separate realm so accidental dependencies on extension globals fail here too.
function browser(t) {
  const { send } = install(t);
  const page = {
    location: { href: "https://example.invalid/" },
    document: { title: "Tab", body: { innerText: "Page" } },
    window: { getSelection: () => "Selection" }
  };
  const errors = [], requests = [], ui = {}, menus = [], listeners = {};
  const event = key => ({ addListener: fn => { listeners[key] = fn; } });
  const chrome = {
    runtime: {
      onMessage: event("message"), onInstalled: event("installed"),
      sendNativeMessage(name, request, callback) {
        assert.equal(name, host);
        requests.push(request);
        callback(request.action === "open" ? { ok: false, error: "App unavailable" } : send(request));
      }
    },
    tabs: { query: async ({ active, currentWindow }) => active && currentWindow ? [{ id: 42 }] : [] },
    contextMenus: { create: menu => menus.push(menu), onClicked: event("menu") },
    scripting: {
      async executeScript({ target, func, args = [] }) {
        assert.equal(target.tabId, 42);
        return [{ result: runInNewContext("(" + func + ")(...args)", { ...page, args }) }];
      }
    }
  };
  function execute(files) {
    const scope = createContext({
      chrome, console: { error: (...args) => errors.push(args) },
      document: { getElementById: id => ui[id] },
      importScripts: (...names) => names.forEach(run)
    });
    function run(name) { return runInContext(source(name), scope, { filename: name }); }
    return files.map(run).at(-1);
  }
  function popup() {
    const html = source(manifest.action.default_popup);
    for (const [, id] of html.matchAll(/ id="([^"]+)"/g)) {
      ui[id] = { addEventListener: (type, fn) => { ui[id][type] = fn; } };
    }
    return execute(Array.from(html.matchAll(/<script src="([^"]+)"/g), match => match[1]));
  }
  const worker = () => execute([manifest.background.service_worker]);
  return { page, errors, requests, ui, menus, listeners, chrome, popup, worker,
    saved: () => send({ action: "context" }) };
}

test("popup pings, captures whole Unicode characters and reports failures", async t => {
  const { popup, ui, chrome, page, saved, requests } = browser(t);
  page.document.body.innerText = "a".repeat(29999) + "🌎";
  page.window.getSelection = () => "b".repeat(7999) + "🌎more";
  await popup();
  assert.equal(ui.status.textContent, "Talos is ready.");
  await ui.save.click();
  assert.equal(ui.status.textContent, "Page context saved.");
  const context = saved();
  assert.equal(context.text, "a".repeat(29999));
  assert.equal(context.selection, "b".repeat(7999));
  assert.equal(context.title, "Tab");
  await ui.open.click();
  assert.equal(ui.status.textContent, "Open failed: App unavailable");
  chrome.tabs.query = async () => [];
  await ui.save.click();
  assert.match(ui.status.textContent, /No active tab\./);
  assert.deepEqual(requests.map(r => r.action), ["ping", "page", "open"]);
});

test("a late startup ping cannot hide a newer failure", async t => {
  const { popup, ui, chrome } = browser(t);
  let finish;
  chrome.runtime.sendNativeMessage = (_name, _request, callback) => { finish = callback; };
  const startup = popup();
  chrome.runtime.sendNativeMessage = (_name, _request, callback) => {
    chrome.runtime.lastError = { message: "Host disconnected" };
    callback();
    delete chrome.runtime.lastError;
  };
  await ui.ping.click();
  finish({ ok: true });
  await startup;
  assert.equal(ui.status.className, "status error");
  assert.match(ui.status.textContent, /Host disconnected/);
});

test("context menu uses the clicked selection, skips unrelated events and catches denied saves", async t => {
  const { worker, listeners, menus, page, chrome, errors, requests, saved } = browser(t);
  worker();
  listeners.installed();
  assert.equal(menus.length, 1);
  assert.deepEqual(Array.from(menus[0].contexts), ["page", "selection"]);
  const tab = { id: 42 };
  const info = { menuItemId: menus[0].id, selectionText: "Selected in frame" };
  await listeners.menu(info);
  await listeners.menu({ menuItemId: "other" }, tab);
  assert.equal(requests.length, 0);
  page.document.body = { innerText: "Unselected content must stay out of the saved excerpt." };
  await listeners.menu(info, tab);
  assert.equal(saved().selection, info.selectionText);
  assert.equal(saved().text, "");
  assert.equal(manifest.host_permissions, undefined);
  assert.equal(errors.length, 0);
  page.location.href = "";
  await listeners.menu(info, tab);
  assert.match(String(errors.at(-1)), /Missing page URL/);
  chrome.scripting.executeScript = async () => { throw new Error("Restricted page"); };
  await listeners.menu(info, tab);
  assert.match(String(errors.at(-1)), /Restricted page/);
  assert.equal(requests.length, 2);
  assert.equal(saved().url, "https://example.invalid/");
});

test("service worker propagates native failures and keeps the response channel open", async t => {
  const { worker, listeners, requests } = browser(t);
  worker();
  assert.equal(listeners.message({ type: "unrelated" }, {}, assert.fail), undefined);
  assert.equal(requests.length, 0);
  function relay(action) {
    return new Promise(resolve => {
      const message = { type: "native", payload: { action } };
      assert.equal(listeners.message(message, {}, resolve), true);
    });
  }
  assert.equal((await relay("ping")).response.app, "Talos");
  const failed = await relay("unknown");
  assert.equal(failed.ok, false);
  assert.match(failed.error, /Unknown action/);
});
