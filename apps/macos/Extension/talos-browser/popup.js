let latestAction = 0;

// A late startup ping must never replace the result of a newer button click.
function bindAction(id, action, success, failure) {
  async function run() {
    const current = ++latestAction;
    const status = document.getElementById("status");
    try {
      await action();
      if (current !== latestAction) return;
      status.textContent = success;
      status.className = "status";
    } catch (error) {
      if (current !== latestAction) return;
      status.textContent = failure + error.message;
      status.className = "status error";
    }
  }
  document.getElementById(id).addEventListener("click", run);
  return run;
}

bindAction("save", async () => {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  await saveTab(tab);
}, "Page context saved.", "Save failed: ");

bindAction("open", () => sendNative({ action: "open" }), "Opening Talos.", "Open failed: ");
const ping = bindAction("ping", () => sendNative({ action: "ping" }), "Talos is ready.", "Native host unavailable: ");
ping();
