# Privycs VPN — Desktop App Privacy Policy

Information pursuant to **Art. 13 and 14 of the General Data Protection Regulation (GDPR)** for the *Privycs VPN* Desktop application — the **Windows, macOS and Linux** builds — distributed as a direct download. This single policy applies to all three desktop operating systems; their data handling is identical (one shared codebase) and only the platform mechanism for tunnels, DNS and the kill switch differs.

**Effective date:** 1 January 2027

This policy is specific to the **desktop application**. It complements, and is consistent with, the general [Privacy Policy](/docs/privacy) (website and management platform) and the [Legal Notice](/docs/legal-notice). The separate [Android App Privacy Policy](/docs/android-client-privacy) covers the Android build. Where an app-specific policy and the general policy differ in scope, the relevant one applies to the respective product. This document describes the app's actual behaviour as implemented in its source code; if a future app version changes data handling, this policy is updated before that version is released.

---

## 1. Data Controller

**Peter Höllwarth**
Email: **support@privycs.com**
Web: https://www.privycs.com

Full identifying and address details: see the [Legal Notice](/docs/legal-notice). No Data Protection Officer is required for processing of this scale; data-protection enquiries are handled via the address above.

---

## 2. Summary and core principle

Privycs VPN is a **self-hosted VPN management client**, **not** a VPN service/provider. It runs no VPN servers that your traffic passes through, provides no exit IP, and sells no tunnels or bandwidth. The encrypted VPN tunnel is established **between your computer and a gateway that you configure** (your own self-hosted server, a commercial provider whose config you import, or a Privycs-operated gateway you separately control and have access to).

By design the controller **operates no server that receives your personal data through the app**, except for the narrowly-listed cases in Section 4. The app contains **no analytics, tracking or advertising SDKs**. It includes a crash-reporting component that is **off by default** and sends reports only if you switch it on (Section 4), and performs **no automatic update checks**. It does **not** log, inspect, store, transmit, or sell the contents of your VPN traffic.

---

## 3. Data stored exclusively on your device

The following is held only in the app's per-user storage directory on your computer and is **not transmitted to the controller**. The controller therefore has no copy and performs no server-side processing of it:

- Imported VPN configuration files (WireGuard/AmneziaWG `.conf`, OpenVPN `.ovpn`, IPSec `.sswan`/`.mobileconfig`), **including the private keys, certificates and credentials they contain**.
- Optional Pro feature: the gateway URL and API key you enter.
- Connection/pool/rule settings: connection names, protocols, per-connection DNS overrides, Wi-Fi SSID/BSSID lists you enter for on-demand rules, kill-switch / split-tunnel / theme / on-demand preferences, pool definitions and state.
- Local diagnostic log files for your own troubleshooting; viewable/clearable in-app. The app never uploads these files. If you switch on crash reports, a report can contain recent technical log events (Section 4).
- A bundled offline IP-to-country database (contains no personal data; used locally, makes no network request).
- Optional **encrypted backup** files you create: the connections registry and settings, serialized and encrypted locally with **AES-256-GCM** using a key derived from your passphrase (≥600,000 KDF iterations). The backup is created on your explicit action, stays where you save it, and is **never uploaded** by the app. Only you hold the passphrase.

Wi-Fi SSID/BSSID values are evaluated **only locally** for your on-demand rules and are never transmitted off the device.

**Legal basis:** Not applicable as controller processing — this data does not leave your device and is under your sole control (Art. 5/Art. 4(2) GDPR: no processing by the controller occurs).

---

## 4. Data that leaves the device — purposes, recipients, legal bases

| # | Processing | Data | Recipient | When | Legal basis |
|---|---|---|---|---|---|
| 4.1 | VPN tunnel + optional config pull/refresh (Pro) | Your API key (Bearer) and config requests; tunnel traffic is end-to-end between you and your gateway | **Only the gateway you configure** (no hardcoded/default Privycs host) | When you connect, or use the optional Pro pull feature with a gateway URL + API key you entered | Art. 6(1)(b) — performance of the function you requested |
| 4.2 | Public-IP → country lookup, used to choose a nearby server; the country is determined on the device | Your public IP address (only the network request itself; no identifiers, nothing about your device or VPN) | Third parties, first success wins: **Cloudflare** (`1.1.1.1/cdn-cgi/trace`), **Cloudflare** (`icanhazip.com`), **Mullvad** (`am.i.mullvad.net`). On total failure an **offline timezone heuristic** is used (no request) | At app start and, after a network change, when the country is needed again; the result is cached for up to 1 hour. There is currently no setting to switch this off | Art. 6(1)(f) — legitimate interest in choosing a suitable server for your location |
| 4.3 | Opening documentation / help | Standard HTTPS request metadata (IP, timestamp, user-agent), as for any website visit | **Privycs web server** (www.privycs.com). The Help screen loads the guide inside the app; links open in your default browser | Only when you open the Help screen or click a docs link | Art. 6(1)(f) — providing documentation; governed by the general [Privacy Policy](/docs/privacy) |
| 4.4 | Pro license purchase (optional) | Purchase is made **on our website**, handled by our payment provider; the desktop app itself validates the resulting cryptographically-signed (ed25519) license key **offline** and does **not** transmit it | **LemonSqueezy** (merchant of record / payment processor) for the website purchase only | Only if you buy Pro | Art. 6(1)(b) — performing the purchase you initiated; LemonSqueezy processes payment data as its own controller under its policy |
| 4.5 | Tunnel health check and MTU measurement | Regular reachability test (ping or connection attempt) to an address on the internet; it carries no content about you. If traffic is not routed through the tunnel, the recipient sees your public IP address | **Cloudflare** (`1.1.1.1`) by default, or the address you set | While connected: by default for pools only, adjustable or switched off in Settings; MTU measurement only when you start it | Art. 6(1)(f) — legitimate interest in detecting a dead tunnel |
| 4.6 | Optional crash reports | Technical error report, random installation ID (details below) | **Privycs crash server** (`crashes.privycs.com`, operated by the controller in Germany) | Only if you switch on crash reports in Settings; **off by default** | Art. 6(1)(a) — your consent |
| 4.8 | Check for a new version | The request itself (your IP address, time). No app version, device details, identifier or account are sent, and if you install the update, the download of the new version | **Privycs web server** (www.privycs.com) | Once a day while the app is running; can be switched off in Settings under About | Art. 6(1)(f) — legitimate interest in you being able to run a current, secure version |

These third parties are independent controllers for the data they receive and process it under their own privacy policies (Cloudflare, Mullvad, and LemonSqueezy). The data shared is minimal and, for 4.2 and 4.5, incidental to a normal network request.

DNS servers you choose in the app, and the servers in your own VPN configurations, are contacted as you configured them. **The app makes no other network connections.** In particular, there is no background connection to a Privycs server apart from the daily version check (4.8) and, if you switched them on, crash reports. On Linux, if you set up the Privycs package repository, your package manager also contacts www.privycs.com when it looks for updates.

### 4.7 Optional crash reports — details

Crash reporting is **off by default**. Nothing is sent, and the reporting component is not started, until you switch on **Anonymous crash reports** in the app's Settings, under Diagnostics. You can switch it off again at any time; the app then stops sending.

**What a report contains**

- The error and its technical trace, including details of the affected part of the user interface, and up to 50 preceding technical log events from the app.
- App version, operating system and version, processor architecture, language and time zone. Also technical details of the computer, such as the number of processor cores.
- A random installation ID, created on your device and used only to recognise that several reports come from the same installation. It is not linked to your API key, license key, email address or any account. While the option is on, the component can also send the start and end of an app session with this ID.

**What is removed first.** Before a report leaves the device, the app automatically removes HTTP request data, the device's host name, and text it recognises as a public IP address, a long access token or key, a Wi-Fi name (SSID) or a personal folder path. Addresses from private networks, such as `192.168.x.x`, are kept. This filter works by pattern matching, so it cannot be ruled out that an error message contains another detail, such as a connection or server name. No screenshots or session recordings are made, and the contents of your VPN traffic are never included.

**Your IP address.** As with any internet request, our server technically receives the public IP address the report is sent from. It is not stored with the report and not written to the log of received reports. Because the installation ID links reports from the same installation, we nevertheless treat the reports as personal data.

**Recipient and storage.** Reports go to `crashes.privycs.com`, a server the controller operates itself in Germany (hosting: Hetzner Online GmbH). They are not passed to an analytics or crash-reporting provider and are used only to find and fix faults. Reports are deleted automatically after 90 days; only a summary without the installation ID remains, such as the type of error and how often it occurred. You can ask for earlier deletion at support@privycs.com; the Diagnostic ID shown below the crash report switch in Settings lets us find your reports. It stays visible after you switch crash reports off. In older app versions without it, the approximate time of the crash and your operating system help.

**Legal basis:** your consent (Art. 6(1)(a) GDPR), which you can withdraw at any time by switching the option off. Withdrawal does not affect processing that took place before it.

---

## 5. International transfers

The recipients in Sections 4.2, 4.4 and 4.5 may process the request outside the EEA, including in the United States (Cloudflare and LemonSqueezy are US-based; Mullvad is EU/Sweden-based). For 4.2 and 4.5 the data is at most your public IP address and standard request metadata. These providers maintain their own transfer safeguards (e.g. EU Standard Contractual Clauses / Data Privacy Framework participation, as applicable to each provider). The controller itself does not transfer your personal data outside the EEA; optional crash reports are stored in Germany.

---

## 6. Data the app does NOT collect or process

Apart from the optional crash reports described in Section 4, no collection or transmission, and in no case any sale, ad-sharing, tracking or profiling, of: device location/GPS; advertising or device identifiers; machine name, MAC, serial or hardware fingerprint; contacts, files outside the configs you import, microphone or camera; the list of installed applications (the per-app split-tunnel screen enumerates processes **locally** only); behavioural/usage analytics; VPN traffic contents. There is **no user account or sign-up** in the app, and **no automatic update telemetry**.

---

## 7. OS integration and the privileged helper

To create VPN tunnels and enforce the kill switch, the desktop client installs a small **privileged helper** that runs with elevated rights, local to your machine:

| Platform | Helper mechanism | Kill switch |
|---|---|---|
| Windows | Service via the Service Control Manager (SCM) | Windows Filtering Platform (WFP) |
| macOS | `LaunchDaemon` (root), approved by you on first connect | packet filter (pf) |
| Linux | `systemd`-managed privileged helper | `iptables` sinkhole chain (snapshot + rollback) |

The helper exists **solely** to configure the network interface, routes, DNS and firewall rules for the tunnel you start, and to tear them down again. It communicates only over **local inter-process channels** (local socket / named pipe), processes no personal data beyond what is needed locally for the active tunnel, and **transmits nothing off the device**. You can uninstall the helper from the app's Settings.

---

## 8. Retention and security

All app data lives on your computer. **Uninstalling the app does not remove your app data**, so that a later reinstall finds your connections again. This includes the random installation ID. To remove it, delete the folder `privycs-vpn` after uninstalling: on Windows in `%LOCALAPPDATA%`, on macOS in `~/Library/Application Support`, on Linux in `~/.local/share`. Backup files you exported yourself remain wherever you saved them until you delete them. You can clear logs and delete connections/pools/configs in-app at any time. The controller stores none of it server-side. The only exception is crash reports, if you switched them on (Section 4); deleting the app does not delete reports already sent. Storage is in your per-user profile directory under the operating system's normal file permissions; encrypted backups use AES-256-GCM with a high-iteration key derivation and are only as recoverable as the passphrase you choose. All outbound requests in Section 4 use HTTPS/TLS. The third parties in Section 4 apply their own retention to anything they receive.

---

## 9. Your rights (GDPR)

You have the rights of **access (Art. 15)**, **rectification (Art. 16)**, **erasure (Art. 17)**, **restriction (Art. 18)**, **data portability (Art. 20)** and **objection (Art. 21)**, and the right to **withdraw consent** at any time where processing is based on consent (without affecting prior lawful processing). There is **no automated decision-making or profiling within the meaning of Art. 22**. In practice these rights are largely satisfied by your direct, local control of the data and by deleting the app data folder (see above). The controller holds app-collected personal data only if you switched on crash reports or contacted our server as described in Section 4.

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
Android build: [Android App Privacy Policy](/docs/android-client-privacy)

*Last updated: 1 January 2027*
