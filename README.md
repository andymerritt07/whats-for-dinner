# What's for Dinner

A Mac app that plans family dinners, learns what your family doesn't like, and sends the shopping list to your Kroger cart.

## Install or update

Paste into Terminal (Applications > Utilities > Terminal):

```bash
curl -fsSL https://raw.githubusercontent.com/andymerritt07/whats-for-dinner/main/install.sh | bash
```

After that, What's for Dinner checks for new versions by itself and asks before updating.

## Build
Needs only Apple's Command Line Tools (already installed).

    ./build.sh            # builds build/What's for Dinner.app
    ./build.sh --install  # builds and copies it to /Applications
    ./build.sh --publish  # universal build, released on GitHub; installed copies offer the update

Download: https://github.com/andymerritt07/whats-for-dinner/releases/latest
The app checks for new versions by itself and asks "Update & Relaunch"
(also What's for Dinner > Check for Updates...).

## Layout
- `web/` – the interface (HTML/CSS/JS). `recipes.js` holds the 100 recipes; only ever append new ones.
- `mac/main.swift` – the native window, saving, and the Kroger API (keys and sign-in are kept in the Keychain).
- `mac/make-icon.swift` – draws the app icon.
- Data lives in `~/Library/Application Support/WhatsForDinner/` with daily backups in `Backups/`.

## Kroger setup
1. Create an app at developer.kroger.com (Production; Cart, Products, Locations, Identity APIs).
2. Redirect URI: `http://localhost:8723/callback`
3. Paste the client ID and secret into Settings, connect your account, and pick your store.

## Using it on a phone

While the Mac app is open, it also serves the app on your home Wi-Fi at port 8724.
Settings on the Mac shows the address and a QR code (for example `http://<your-mac>.local:8724`).
Open it in the phone's browser, then use Share → Add to Home Screen.

- Phones share the Mac's data file; each device checks for changes every few seconds.
- Kroger keys and sign-in are set up on the Mac only; phones can still send the list to the cart.
- Only private-network addresses are answered, and the API needs a custom header so other websites can't call it.
- Closing the window keeps the app running; quit it (⌘Q) to stop serving.
