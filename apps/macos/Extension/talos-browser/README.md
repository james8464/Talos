# Talos Browser Bridge

1. Put Talos in its permanent location. Choose **Talos → Settings → Tools → Set Up Chrome Extension…**. This registers the bundled helper for the current user and selects the extension folder in Finder.
2. Open `chrome://extensions` in Chrome, enable Developer mode, choose **Load unpacked**, and select that folder. Repeat setup after moving the app. Reload the extension after updates.
3. Use the popup or context menu to save a page or selection. In Talos, choose **File → Insert Saved Browser Text…**, review the preview and choose **Add to Draft**. Review the draft before sending it to a model.

The extension reads the active tab on request. The latest capture replaces the previous one in `~/Library/Application Support/Talos/browser/page-context.json`. It may include sensitive text, the page title and the full URL. The draft uses only the site hostname and the previewed excerpt. Delete the file to clear the capture.

To uninstall, remove the extension in Chrome and the files installed by setup under `~/Library/Application Support` at `Talos/Chrome Extension` and `Google/Chrome/NativeMessagingHosts/app.talos.native.json`. Clearing a capture does not change existing drafts or messages.

Developers can instead run `make build` followed by `apps/macos/scripts/install-native-host.sh` from the repository root and load the source extension folder directly.
