# Privycs VPN — iOS App Privacy Policy

Information pursuant to **Art. 13 and 14 of the General Data Protection Regulation (GDPR)** for the *Privycs VPN* iOS/iPadOS application (bundle `com.privycs.vpn`), distributed via Apple TestFlight and the App Store.

**Effective date:** 1 January 2027

This policy is specific to the **iOS application**. It complements, and is consistent with, the general [Privacy Policy](/docs/privacy) (website and management platform) and the [Legal Notice](/docs/legal-notice). It describes the app's actual behaviour as implemented in its source code; if a future app version changes data handling, this policy is updated before that version is released.

---

## 1. Data Controller

**Peter Höllwarth**
Email: **support@privycs.com**
Web: https://www.privycs.com

Full identifying and address details: see the [Legal Notice](/docs/legal-notice). No Data Protection Officer is required for processing of this scale; data-protection enquiries are handled via the address above.

---

## 2. Summary and core principle

Privycs VPN is a **self-hosted VPN management client**, **not** a VPN service/provider. It runs no VPN servers that your traffic passes through, provides no exit IP, and sells no tunnels or bandwidth. The encrypted VPN tunnel is established **between your device and a gateway that you configure** (your own self-hosted server, or a Privycs-operated gateway you separately control and have access to).

By design the controller **operates no server that receives your personal data through the app**, except for the narrow cases in Section 4. The app contains **no analytics, tracking or advertising SDKs**. It includes a crash-reporting component that is **off by default** and sends reports only if you switch it on (Section 4). It does **not** log, inspect, store, transmit, or sell the contents of your VPN traffic. There is **no user account or sign-up**.

---

## 3. Data stored exclusively on your device

Held only in the app's private, OS-sandboxed storage (iOS Keychain + the app's App Group container) and **not transmitted to the controller**:

- Imported VPN configuration files (WireGuard/AmneziaWG `.conf`, OpenVPN `.ovpn`, IPSec `.sswan`), **including the private keys, certificates and credentials they contain** — stored encrypted via the iOS Keychain.
- Optional Pro feature: the gateway URL and API key you enter (Keychain-stored).
- Connection / pool / rule settings: connection names, protocols, per-connection and per-pool DNS overrides, Wi-Fi SSID/BSSID lists you enter for on-demand rules, kill-switch / split-tunnel / theme / on-demand preferences, pool definitions and runtime state.
- Local diagnostic log files (rotating, capped) for your own troubleshooting; viewable/clearable in-app. The app never uploads these files. If you switch on crash reports, a report can contain recent technical log events (Section 4).
- The encrypted backup file you choose to export (AES-256-GCM; you control where it is saved).

Wi-Fi SSID/BSSID values are evaluated **only locally** for your on-demand rules and are never transmitted off the device.

**Legal basis:** Not applicable as controller processing — this data does not leave your device and is under your sole control (Art. 4(2) GDPR: no processing by the controller occurs).

---

## 4. Data that leaves the device — purposes, recipients, legal bases

| # | Processing | Data | Recipient | When | Legal basis |
|---|---|---|---|---|---|
| 4.1 | VPN tunnel + optional config pull/refresh | Your API key (Bearer), config requests; tunnel traffic is end-to-end between you and your gateway | **Only the gateway you configure** (no hardcoded/default Privycs host) | When you connect or use the Pro pull feature | Art. 6(1)(b) — performance of the function you requested |
| 4.2 | Pro in-app purchase | Purchase/transaction handled entirely by Apple's StoreKit; the app receives only a signed transaction it can verify | **Apple** (App Store / StoreKit) | Only if you buy Pro | Art. 6(1)(b) |
| 4.3 | Optional cross-platform license redeem | The signed Apple transaction is exchanged for an ed25519 license at your gateway | **Only the gateway you configure** | Only if you redeem Pro across platforms | Art. 6(1)(b) |
| 4.4 | Public-IP → country lookup, used for automatic protocol selection; the country is determined on the device | Your public IP address (only the network request; no identifiers, nothing about your device or VPN) | Third parties: **Cloudflare (1.1.1.1)**, **ipify.org**, **ifconfig.me** (first success wins) | At app start and after a network change; the result is otherwise cached for up to 1 hour. There is currently no setting to switch this off | Art. 6(1)(f) — legitimate interest in choosing a suitable server and protocol for your location |
| 4.5 | In-app Help content | Standard HTTPS request metadata (IP, timestamp, user-agent), as for any website visit | **Privycs web server** (www.privycs.com) | Only when you open the user guide or a documentation link | Art. 6(1)(f) — providing documentation |
| 4.6 | Tunnel health check, pool check and MTU measurement | Regular reachability test (ping or connection attempt) to an address on the internet; it carries no content about you. If traffic is not routed through the tunnel, the recipient sees your public IP address | **Cloudflare** (`1.1.1.1`) by default, or the address you set | While connected and the app is open, adjustable or switched off in Settings; when no pool member can be reached; MTU measurement only when you start it | Art. 6(1)(f) — legitimate interest in detecting a dead tunnel |
| 4.7 | Linking an Apple TV | Device type, app version and a short-lived link code; standard HTTPS request metadata | **Privycs gateway** (gateway.privycs.com) | Only in the Apple TV app, when you link the TV with a code | Art. 6(1)(b) |
| 4.8 | Optional crash reports | Technical error report, random installation ID (details below) | **Privycs crash server** (`crashes.privycs.com`, operated by the controller in Germany) | Only if you switch on crash reports in Settings; **off by default** | Art. 6(1)(a) — your consent |
| 4.10 | Check for a new version | The request itself (your IP address, time). No app version, device details, identifier or account are sent | **Privycs web server** (www.privycs.com) | Once a day while the app is open; can be switched off in Settings under About | Art. 6(1)(f) — legitimate interest in you being able to run a current, secure version |

QR-code import is processed **entirely on-device** by Apple's AVFoundation camera framework — no third-party scanner module, no network request. Data you send from the app to your own Apple TV goes directly to that device on your local network.

The third parties in 4.2, 4.4 and 4.6 are independent controllers for the data they receive and process it under their own privacy policies.

DNS servers you choose in the app, and the servers in your own VPN configurations, are contacted as you configured them. **The app makes no other network connections.**

### 4.9 Optional crash reports — details

Crash reporting is **off by default**. Nothing is sent, and the reporting component is not started, until you switch on **Anonymous crash reports** in the app's Settings (on iPhone, iPad and Mac under Privacy; on Apple TV from version 1.1.6.10, earlier versions have no crash reports). You can switch it off again at any time; the app then stops sending.

**What a report contains**

- The error and its technical trace, and up to 50 preceding technical log events from the app.
- App version, operating system and version, processor architecture, language and time zone. Depending on the platform also the device model and device state, such as memory, storage, battery level, screen size and connection type.
- A random installation ID, created on your device and used only to recognise that several reports come from the same installation. It is not linked to your API key, license key, email address or any account. While the option is on, the component can also send the start and end of an app session with this ID.

**What is removed first.** Before a report leaves the device, the app automatically removes HTTP request data, the device's host name, and text it recognises as a public IP address, a long access token or key, a Wi-Fi name (SSID) or a personal folder path. Addresses from private networks, such as `192.168.x.x`, are kept. This filter works by pattern matching, so it cannot be ruled out that an error message contains another detail, such as a connection or server name. No screenshots or session recordings are made, and the contents of your VPN traffic are never included.

**Your IP address.** As with any internet request, our server technically receives the public IP address the report is sent from. It is not stored with the report and not written to the log of received reports. Because the installation ID links reports from the same installation, we nevertheless treat the reports as personal data.

**Recipient and storage.** Reports go to `crashes.privycs.com`, a server the controller operates itself in Germany (hosting: Hetzner Online GmbH). They are not passed to an analytics or crash-reporting provider and are used only to find and fix faults. Reports are deleted automatically after 90 days; only a summary without the installation ID remains, such as the type of error and how often it occurred. You can ask for earlier deletion at support@privycs.com; the Diagnostic ID shown below the crash report switch in Settings lets us find your reports. It stays visible after you switch crash reports off. Apple TV shows it in groups of four characters; the spaces are not part of it. In older app versions without it, the approximate time of the crash and your device model help.

**Legal basis:** your consent (Art. 6(1)(a) GDPR), which you can withdraw at any time by switching the option off. Withdrawal does not affect processing that took place before it.

### 4.11 Asking for the TestFlight beta on our website — details

This concerns only the form on www.privycs.com/app/ios, not the app. If you ask for an invitation there, we process your **name, email address and your optional note** to decide on the request and to invite you. If we approve it, we pass your name and email address on to **Apple**, which sends you the invitation. Apple only allows members of our App Store Connect account to take part in this kind of test, so you become a member with the role "Marketing", limited to our apps for iPhone, iPad, Apple TV and Mac. **Other testers in the account may be able to see your name and email address.** Your IP address is used for a few minutes in memory to limit the number of requests; the web server's usual access log applies as for any website visit.

**Legal basis:** your consent (Art. 6(1)(a) GDPR). You can withdraw it at any time by writing to support@privycs.com; we then remove you from the test and from App Store Connect.

**Retention:** a declined request is deleted at once, an unanswered one after 30 days. Once you are in the test, we delete our copy 30 days after the invitation; your membership at Apple stays until you leave the test or we end it. The notification mail in our mailbox is deleted when it is no longer needed for the test.

---

## 5. International transfers

**Apple** (App Store / StoreKit / TestFlight) processes purchase and app-distribution data under Apple's own privacy policy and may do so outside the EEA. The recipients in Sections 4.4 and 4.6 (Cloudflare, ipify, ifconfig.me) operate globally and may process the request — at most your IP address and standard request metadata — outside the EEA, including in the United States. The controller itself does not transfer your personal data outside the EEA; optional crash reports are stored in Germany.

---

## 6. Data the app does NOT collect or process

Apart from the optional crash reports described in Section 4, no collection or transmission, and in no case any sale, ad-sharing, tracking or profiling, of: **device location/GPS** (see the Wi-Fi note below); advertising identifier (IDFA); device identifiers; contacts, call logs, messages, calendar, microphone, photos; the list of installed apps; behavioural/usage analytics; VPN traffic contents. There is **no user account or sign-up**, and the app integrates **no analytics or advertising SDK**.

**Wi-Fi name — important clarification.** To match On-Demand & Network Rules against the current Wi-Fi network (e.g. "VPN off on my home Wi-Fi"), the app reads the current SSID/BSSID via Apple's `NEHotspotNetwork`, which requires the **Access Wi-Fi Information** capability and **Location-When-In-Use** permission (iOS ties Wi-Fi-name visibility to location). Privycs uses these **exclusively to read the Wi-Fi name/BSSID locally on the device for rule matching while the app is in the foreground**. It does **not** read GPS, does **not** derive, store, or transmit your geographic location, and sends neither the Wi-Fi name nor a location off the device. You may decline location/Wi-Fi access — then SSID/BSSID rules don't match, but network-type rules still work.

(Independently of the app, Apple and iOS process some data — e.g. for app distribution, TestFlight, StoreKit and OS-level diagnostics — under Apple's own policies; this is a platform layer outside the app's data handling.)

---

## 7. iOS permissions & entitlements

| Permission / entitlement | Purpose |
|---|---|
| Personal VPN / NetworkExtension (`com.apple.developer.networking.vpn.api`, `…networkextension`) | Establish and control the VPN tunnel |
| Access Wi-Fi Information (`…networking.wifi-info`) + Location-When-In-Use | **Only** to read the current Wi-Fi name (SSID) / BSSID locally for on-demand rules; never for geolocation |
| Camera (`NSCameraUsageDescription`) | On-device QR-code scanning for config import; no images stored or transmitted |
| Background modes (fetch / processing) | Best-effort background pool rotation (`BGTaskScheduler`) |
| App Group + Keychain access group | Share encrypted config/state between the app and its NetworkExtension |

Contacts, photos, microphone, calendar, motion, and tracking (App Tracking Transparency) are **not** requested — the app performs no tracking.

---

## 8. Retention and security

All app data lives on your device. Deleting the app deletes its files. **Entries in the Keychain can stay on the device after the app is deleted**: this concerns the random installation ID, the gateway URL/API key and stored configs and keys. They are readable only by Privycs apps and are used again if you reinstall. To remove configs, delete them in the app before you delete the app. **Mac app:** the certificate and key of an IPSec connection are also stored in your login keychain, because macOS reads them from there. They stay there after you delete the connection or the app; you can remove them with Apple's Keychain Access app. You can clear logs and delete connections/pools/configs in-app at any time. The controller stores none of it server-side. The only exception is crash reports, if you switched them on (Section 4); deleting the app does not delete reports already sent. Configs, keys and the gateway URL/API key are stored encrypted in the **iOS Keychain**; the app runs in Apple's per-app sandbox with iOS file-level encryption at rest. Backups you export are encrypted with AES-256-GCM under a passphrase you choose. All outbound requests use HTTPS/TLS. Apple applies its own retention to purchase/distribution data it receives.

---

## 9. Your rights (GDPR)

You have the rights of **access (Art. 15)**, **rectification (Art. 16)**, **erasure (Art. 17)**, **restriction (Art. 18)**, **data portability (Art. 20)** and **objection (Art. 21)**, and the right to **withdraw consent** at any time where processing is based on consent (without affecting prior lawful processing). There is **no automated decision-making or profiling within the meaning of Art. 22**. In practice these rights are largely satisfied by your direct, local control of the data and by deleting the app. The controller holds app-collected personal data only if you switched on crash reports or contacted our server as described in Section 4.

To exercise your rights: **support@privycs.com**.

---

## 10. Right to lodge a complaint

You have the right to lodge a complaint with the competent supervisory authority:

**Austrian Data Protection Authority**
Barichgasse 40–42, 1030 Vienna, Austria
Phone: +43 1 52 152-0
Email: dsb@dsb.gv.at
Web: https://www.dsb.gv.at

---

## 11. Children

Privycs VPN is a technical administration tool intended for adults. It is **not directed to children** and we do not knowingly process children's data.

---

## 12. Changes

This policy is updated whenever the app's data handling changes, before the affected version ships. The current version, with its effective date, is always available at this URL.

---

## 13. Contact

Privacy / data-protection enquiries: **support@privycs.com**
Legal-entity and address details: [Legal Notice](/docs/legal-notice)
General website/platform privacy: [Privacy Policy](/docs/privacy)

*Last updated: 2 January 2027*
