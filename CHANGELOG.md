# Changelog

## Unreleased

- Rebuild the AI bridge on the stable hotspot-only version (08e3576) and add only same-Wi-Fi support: hotspot always posts to 172.20.10.1; other Wi-Fi uses the address saved for that network, else one UDP broadcast. Never tries an address on another network.
- Read all queued wake packets at once and send a single update.
- Ask KOReader to restore Wi-Fi at most every 30 s; wait 2 s after resume first.
- Cut page text on a UTF-8 character boundary (a split character made the app reject the page).
- Send the last page after quick page turns; stop all timers when the document closes.
- Release stale WeRead standby guards after a timeout so Kindle can auto suspend again.

## 0.1.0

- Initial KOReader customization set.
- WeRead shelf as home, direct open of cached books.
- Settings / Exit entries in the shelf menu.
- Native top status bar with battery percentage and Wi-Fi text.
- AI bridge plugin for sending the current page to the companion app.
