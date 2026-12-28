importScripts("bridge.js");

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  if (message && message.type === "native") {
    sendNative(message.payload)
      .then((response) => sendResponse({ ok: true, response }))
      .catch((error) => sendResponse({ ok: false, error: error.message }));
    return true;
  }
});

chrome.runtime.onInstalled.addListener(() => {
  chrome.contextMenus.create({
    id: "talos-save-page",
    title: "Save page context for Talos",
    contexts: ["page", "selection"]
  });
});

chrome.contextMenus.onClicked.addListener(async (info, tab) => {
  if (info.menuItemId !== "talos-save-page" || !tab || tab.id === undefined) {
    return;
  }
  try {
    await saveTab(tab, info.selectionText);
  } catch (error) {
    console.error("Talos context save failed", error);
  }
});
