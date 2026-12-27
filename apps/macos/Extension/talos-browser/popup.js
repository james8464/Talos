const HOST = "app.talos.native";

async function native(payload) {
  return new Promise((resolve, reject) => {
    chrome.runtime.sendNativeMessage(HOST, payload, (response) => {
      if (chrome.runtime.lastError) {
        reject(new Error(chrome.runtime.lastError.message));
        return;
      }
      resolve(response);
    });
  });
}

async function pageContext() {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  if (!tab || tab.id === undefined) {
    throw new Error("No active tab.");
  }
  const [{ result }] = await chrome.scripting.executeScript({
    target: { tabId: tab.id },
    func: () => ({
      url: location.href,
      title: document.title,
      text: document.body ? document.body.innerText.slice(0, 30000) : "",
      selection: String(window.getSelection() || "")
    })
  });
  return result;
}

function setStatus(text, isError = false) {
  const element = document.getElementById("status");
  element.textContent = text;
  element.className = isError ? "status error" : "status";
}

async function ping() {
  try {
    const response = await native({ action: "ping" });
    setStatus(response.ok
      ? "Talos is ready."
      : `Host error: ${response.error}`, !response.ok);
    return response;
  } catch (error) {
    setStatus(`Native host unavailable: ${error.message}`, true);
    return null;
  }
}

async function savePage() {
  try {
    const page = await pageContext();
    const response = await native({ action: "page", params: page });
    setStatus(response.ok ? "Page context saved." : `Save failed: ${response.error}`, !response.ok);
  } catch (error) {
    setStatus(error.message, true);
  }
}

async function openApp() {
  try {
    const response = await native({ action: "open" });
    setStatus(response.ok ? "Opening Talos." : `Open failed: ${response.error}`, !response.ok);
  } catch (error) {
    setStatus(error.message, true);
  }
}

document.getElementById("ping").addEventListener("click", ping);
document.getElementById("save").addEventListener("click", savePage);
document.getElementById("open").addEventListener("click", openApp);

ping();
