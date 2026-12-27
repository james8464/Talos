# Talos Browser Bridge

Chrome/Chromium extension that sends page context to Talos through a native
messaging host.

## Install

1. Build the native host:

   ```sh
   make build
   ```

2. Register the native host and extension ID:

   ```sh
   ../../scripts/install-native-host.sh
   ```

3. Open `chrome://extensions`, enable Developer mode, choose **Load unpacked**,
   and select this folder.

The popup checks the host connection, saves the current page or selection, and opens Talos.
