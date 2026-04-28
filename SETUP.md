# FarconNFC — iOS NFC writer for Farcon Rome cards

A native SwiftUI app that writes NDEF URI records to NTAG cards using your iPhone. Use it as a fallback when the desktop ACR122U workflow is unavailable.

The app fetches the manifest and the script-written list from `https://farcon.vercel.app/api/nfc-targets`, then walks remaining cards in stack order. Local progress is persisted via `UserDefaults`.

## Requirements

- macOS with **Xcode 15+**
- **iPhone 7 or later** running iOS 13+ (NFC writing was introduced in iOS 13)
- **Apple ID** signed into Xcode (Settings → Accounts → +)
  - Free tier works; certificate expires in 7 days, re-deploy via Xcode to refresh
- **Lightning / USB-C cable** to the iPhone

## One-time Xcode setup

1. **Create a new project**
   - Xcode → File → New → Project → iOS → App
   - Product Name: `FarconNFC`
   - Interface: **SwiftUI**
   - Language: **Swift**
   - Save anywhere — Xcode creates the project folder.

2. **Replace the generated source files**
   - In Xcode's Project navigator, find `FarconNFCApp.swift` and `ContentView.swift` under the `FarconNFC` group.
   - Replace their contents with the files from this repo:
     - `ios/FarconNFC/FarconNFCApp.swift` → Xcode `FarconNFCApp.swift`
     - `ios/FarconNFC/ContentView.swift` → Xcode `ContentView.swift`

3. **Add the NFC capability**
   - Click the project root in the Project navigator → select the `FarconNFC` target → **Signing & Capabilities** tab.
   - Under **Signing**, set **Team** to your Apple ID's "Personal Team". Bundle Identifier should auto-fill.
   - Click **+ Capability** (top-left of the Capabilities pane) → search "Near Field Communication" → double-click **Near Field Communication Tag Reading**.
   - This creates a `FarconNFC.entitlements` file. Open it. You should see:
     ```
     com.apple.developer.nfc.readersession.formats = ["TAG"]
     ```
   - Add `"NDEF"` to the array (right-click the array key → "Add Item", or open as Source and edit XML):
     ```xml
     <key>com.apple.developer.nfc.readersession.formats</key>
     <array>
       <string>NDEF</string>
       <string>TAG</string>
     </array>
     ```

4. **Add the NFC usage description**
   - In Xcode, find the project's **Info** tab (target → Info), or open `Info.plist` if it's a separate file.
   - Add a new key: `NFCReaderUsageDescription` (Privacy - NFC Scan Usage Description)
   - Value: `Write Farcon attendee cards`

5. **Set deployment target** (only if Xcode picked something newer than iOS 13)
   - Target → **General** tab → Minimum Deployments → iOS **15.0** is safe (the code uses `.task` and `async/await`).

## First build to your iPhone

1. Plug the iPhone into the Mac. Unlock the phone. Tap **Trust** when the prompt appears.
2. In Xcode's top toolbar, click the **device picker** (next to the Run button) and select your iPhone.
3. Press **Cmd+R** to build and run.
4. The app will install and try to launch. You'll get an error like *"Could not launch — untrusted enterprise developer."* This is expected once.
5. On the iPhone: **Settings → General → VPN & Device Management → Developer App** → tap your Apple ID → **Trust**.
6. Back in Xcode, press **Cmd+R** again. App launches.
7. iOS will prompt for NFC permission the first time you tap "Tap to Write". Allow it.

## Daily use

1. Open the app on the iPhone.
2. The header shows progress (`X / 211 written`). The card view shows the next FID.
3. **Tap the "Tap to Write" button** — a system NFC sheet appears.
4. Hold the printed card flat against the **top edge of the back of the iPhone** (where the NFC antenna lives).
5. The sheet shows ✓ Wrote FID N, the app advances to the next card.
6. Lift card, swap from your stack, repeat.

### Tools (collapsible at bottom of screen)

- **Override FID** — type any FID to write out of order (e.g. retry FID 725).
- **Refresh from server** — re-fetch the manifest + script-written list from `farcon.vercel.app/api/nfc-targets`.
- **Reset local progress** — clears only this iPhone's record of phone-written cards. Server-side script-written list is unaffected.

## Re-deploying after the 7-day cert expires

The free Apple ID dev cert expires after 7 days. When you launch the app and it crashes immediately, just plug in the iPhone and Cmd+R from Xcode again. Xcode re-signs and re-installs. No code changes needed.

## Notes on the data flow

- App fetches `https://farcon.vercel.app/api/nfc-targets` at launch and on "Refresh from server".
- The endpoint embeds `dist/nfc-write-report.csv` at build time, so each Vercel deploy refreshes the script-written list.
- Phone progress (which cards _this_ iPhone wrote) lives in `UserDefaults` under `farcon-nfc-phone-written-v1`. Reinstalling the app clears it.
- If you write the same card from two devices, both will mark it locally. No real harm — the card just gets the same URL written twice.

## Troubleshooting

- **"This iPhone does not support NFC"** — only iPhone 7 and later support tag writing. Older models are read-only or no NFC.
- **System NFC sheet shows but never reads** — make sure the card is flat against the upper-rear edge of the phone. The antenna is small.
- **"Tag is not MIFARE / NTAG"** — you presented a different tag type. Our cards are NTAG215.
- **"Tag is locked (read-only)"** — that physical card has set lock bytes (factory or from a botched prior write). It's bricked for further writes; physically replace it.
- **App fetch fails on launch** — check internet. The endpoint is required for the manifest. Future enhancement: cache last response.
