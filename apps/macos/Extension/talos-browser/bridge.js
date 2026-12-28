// Shared by the popup and the classic MV3 service worker.
function sendNative(payload) {
  return new Promise((resolve, reject) => {
    chrome.runtime.sendNativeMessage("app.talos.native", payload, (response) => {
      if (chrome.runtime.lastError) {
        reject(new Error(chrome.runtime.lastError.message));
      } else if (!response?.ok) {
        reject(new Error(response?.error || "Invalid native host response."));
      } else {
        resolve(response);
      }
    });
  });
}

async function saveTab(tab, selectedText = null) {
  if (!Number.isInteger(tab?.id) || tab.id < 0) {
    throw new Error("No active tab.");
  }
  const [capture] = await chrome.scripting.executeScript({
    target: { tabId: tab.id },
    args: [selectedText],
    func: selection => {
      // A split surrogate pair makes the native JSON decoder reject the frame.
      function clip(value, limit) {
        return String(value ?? "").slice(0, limit).replace(/[\uD800-\uDBFF]$/, "");
      }
      return {
        url: location.href,
        title: clip(document.title, 4096),
        // A context-menu selection is a request for that excerpt alone.
        text: selection ? "" : clip(document.body?.innerText, 30000),
        selection: clip(selection ?? window.getSelection(), 8000)
      };
    }
  });
  if (!capture?.result) throw new Error("Could not read page context.");
  return sendNative({ action: "page", params: capture.result });
}
