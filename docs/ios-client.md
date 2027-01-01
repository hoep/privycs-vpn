# iOS VPN Client

[Back to Index](README.md) | [Android Client](android-client.md) | [Desktop Client](desktop-client.md) | [Connect Client](connect-guide.md)

The Privycs VPN iOS Client is a native app (SwiftUI + Apple NetworkExtension) that connects your iPhone or iPad to your Privycs VPN infrastructure. It supports **WireGuard**, **AmneziaWG**, **OpenVPN** and **IPSec/IKEv2** in a single app, with per-SSID On-Demand & Network Rules, VPN pools with rotation, a tunnel-health monitor, an IPv6 leak killswitch, QR / file / gateway import, and an encrypted backup that is byte-compatible with the Android and Desktop clients.

> **Status:** currently in **TestFlight beta**. The App Store release is on the way. This page describes the app's actual behaviour as implemented; honest platform limitations are called out in the last section.

---

## What is the iOS Client?

One native app instead of three (WireGuard, OpenVPN Connect, strongSwan):

- Manages multiple VPN connections from one place, with several protocols and endpoints under one connection
- Switches between AmneziaWG / WireGuard / OpenVPN / IPSec without juggling apps
- Auto-connects by Wi-Fi name (SSID), BSSID, or network type via On-Demand & Network Rules
- Rotates through **VPN pools** (geo-nearest / round-robin / random) with automatic failover
- Pulls configs one-tap from your Privycs gateway, or imports any standards-compliant config
- Backs up everything encrypted, restorable on Android and Desktop too

**Minimum: iOS / iPadOS 17.** iPhone and iPad.

---

## Installation

### TestFlight (current)

1. Open the TestFlight invite link for Privycs VPN on your device.
2. Install **TestFlight** from the App Store if prompted, then tap **Install** for Privycs VPN.
3. On first connect, iOS asks you to **allow Privycs to add VPN configurations** — see *Getting Started*.

### App Store (planned)

The public App Store listing is in preparation. Watch the releases page for the announcement.

---

## Getting Started

### Step 1 — Import a configuration

On the **Configs** tab tap **+** on a connection (or use the **Add** flow):

| Method | Use when |
|--------|----------|
| **Import from file** (`.conf` / `.ovpn` / `.sswan`) | You downloaded a config from your gateway or provider |
| **Scan QR code** | Your gateway generated a QR (WireGuard config or `privycs://enroll` enrollment) |
| **Pull from Privycs Gateway** | Pro feature: enter your gateway URL + API key once, then pull your configs directly |

The app auto-detects the protocol from the extension/content and parses the server address.

### Step 2 — Allow the VPN configuration

On the first connect, iOS shows *"Privycs VPN would like to add VPN configurations"* — tap **Allow** and authenticate. This is Apple's **Personal VPN** consent (NetworkExtension); it's a one-time per-install grant.

### Step 3 — Connect

Tap the large circle on the **Connect** screen. It turns teal, shows the uptime, the server endpoint + a flag/city line, live Download/Upload cards, and a detail panel (VPN IP / Endpoint / Last handshake for WireGuard/AmneziaWG).

### Step 4 — Switch protocols

If a connection holds more than one protocol, a protocol-pill row appears. Each pill shows the protocol and an **×N** count when a protocol has several configs. Tapping a pill switches the active config — if you're connected, the tunnel reconnects with the new protocol.

---

## Protocols

| Protocol | Engine on iOS | Runs in |
|----------|---------------|---------|
| **AmneziaWG** | `amneziawg-apple` (the WireGuardKit module, `libwg-go.a` from amneziawg-go) | In-process NEPacketTunnelProvider |
| **WireGuard** | same unified backend (a config without obfuscation keys runs as vanilla WG) | In-process NEPacketTunnelProvider |
| **OpenVPN** | OpenVPN 3 core with OpenSSL | In-process NEPacketTunnelProvider |
| **IPSec / IKEv2** | Apple **NEVPNManager** Personal VPN (`NEVPNProtocolIKEv2`), certificate auth | System-managed |

### AmneziaWG: built in, zero setup

The AmneziaWG engine is bundled and runs **in-process** inside the NetworkExtension — exactly like vanilla WireGuard, one backend for both. Nothing to install. A config with no obfuscation keys (`Jc`, `S1`–`S4`, `H1`–`H4`, …) simply runs as standard WireGuard.

### Multi-config & failover

A connection can hold many protocols and many endpoints of the same protocol (a failover bag). Re-importing the exact same config updates it in place; a different server is added as a new entry with a disambiguating name.

---

## OpenVPN User Name and Password

Some OpenVPN profiles need a user name and password (`auth-user-pass`), with or without a client certificate. The app asks for them before it connects:

- **Saving is optional.** With **Save** on, they are kept in the app's encrypted storage. With it off, they are only remembered until the app ends.
- **Change them later:** touch and hold the connection (right-click on a Mac), then **Change user name and password**. For a pool, open the pool.
- **Wrong password:** the app says so and asks again.
- **Pools:** you enter them once for all servers in the pool.
- **Automatic connections:** On-Demand and the widget need a saved login. If it is missing, you get a notification, provided you allowed notifications. A login the server has rejected is not repeated automatically, so your account does not get locked.

One-time codes (OTP/2FA) are not supported.

## Certificate Renewal

OpenVPN and IPSec profiles contain a client certificate with an end date. The gateway issues a new one 30 days before that date, and the app fetches it by itself:

- **Automatic renewal** — a Pro feature, for profiles that were pulled from your Privycs gateway. The gateway URL and API key must be set in Settings. The app asks at most once a day (when it is opened or comes to the foreground; iOS also allows it in the background now and then), and again when a connection fails while the certificate is due.
- **Only the certificate and its key are replaced.** Name, MTU, DNS, post-quantum key and all other settings stay as they are. If anything about the new profile is wrong, the old one stays.
- **A running connection is not interrupted.** The new certificate is used from the next connect.
- **Warning in time** — for everyone: from 7 days before the end the app shows the date, for example for profiles imported by hand. After the end it says so when you connect, instead of reporting a timeout.
- **Mac:** IPSec certificates are watched and renewed from macOS 15 on. OpenVPN works on every supported version.

WireGuard and AmneziaWG have no certificates and are not affected.

## On-Demand & Network Rules

Settings → **On-Demand & Network Rules**. A single rule list is the source of truth; the engine walks it top-down on every network change and the first match wins.

**Match types:** Any network · Network type (Wi-Fi / Mobile / Ethernet / Wi-Fi-or-Mobile) · Wi-Fi name **exact** · Wi-Fi name **pattern** (glob, e.g. `Cafe*`) · **BSSID** (access-point MAC, anti-spoofing).

**Actions:** Disconnect (no VPN) · Connect active selection · Connect to a specific connection · Activate a specific pool.

iOS keeps the tunnel up via Apple's **on-demand** mechanism (`NEOnDemandRule`), so the rules survive backgrounding.

> **Wi-Fi name / BSSID matching** requires the **Access Wi-Fi Information** capability and reads the current network via `NEHotspotNetwork` while the app is in the foreground (Apple restriction — iOS only reveals the SSID/BSSID to apps with that entitlement). Network-type and "any" rules work without it.

---

## Kill Switch

On iOS/macOS the kill switch is a real OS-level block: when enabled, the NetworkExtension is configured with *include-all-networks*, so the system routes **all** traffic through the tunnel and **drops** any traffic whenever the tunnel is down or still (re)connecting — nothing leaks onto the open network. Your local network (LAN / printers / AirPlay) stays reachable. A manual disconnect turns the kill switch off for that session (so iOS doesn't immediately reconnect the tunnel you just tore down).

## Tunnel Health

While connected, a reachability monitor probes a configurable target (default `1.1.1.1`) through the tunnel and shows a health pill: 🟢 **Healthy** · 🟡 **Degraded** · 🔴 **Recovering** after repeated failures. Configure interval/target/threshold in Settings → Tunnel Health. (Foreground-only — see platform limits.)

## IPv6 Leak Killswitch

**Always-on, no setting** — identical to Android. Every connect injects an IPv6 sink so a v4-only tunnel can't leak your device's IPv6 traffic out the native interface:

| Protocol | Mechanism |
|----------|-----------|
| WireGuard / AmneziaWG | `::/0` appended to `[Peer].AllowedIPs` |
| OpenVPN | `route-ipv6 ::/0` + `redirect-gateway ipv6` appended |

Idempotent — configs that already cover `::/0` pass through unchanged.

---

## VPN Pools

A pool is a set of server configs the app rotates between by policy — say "Europe Pool" instead of pinning one server.

**Policies:** **Geo-Nearest** (your country → continent → any, random within the cohort) · **Round-Robin** (member-id cursor so the same exit isn't repeated back-to-back) · **Random**.

**Import:** Add Pool → pick a **`.zip`** archive from your provider (all configs inside become members) or individual files. Country is parsed from the `<cc>-<city3>-…` filename pattern.

**Rotation:** a foreground timer rotates at the interval; a `BGTaskScheduler` request covers the backgrounded case (best-effort — see limits). **Resilience:** up to 3 connect attempts per rotation, excluding members within a 30-minute unreachable window; a WireGuard/AmneziaWG member that doesn't pass traffic within a few seconds is marked unreachable and the next candidate is tried; if every member fails but the device clearly has internet, the marks are cleared so the pool never gets permanently stuck.

**Per-pool DNS override** and **split-tunnel bypass** (bypass-CIDRs + "also bypass private networks") are configurable on the pool detail screen.

---

## DNS Override

Settings → **DNS Override** (comma-separated IPs), with per-connection and per-pool overrides taking precedence over the global value. Applied to **WireGuard, AmneziaWG and OpenVPN** (the override replaces the config's DNS / drops server-pushed DNS).

> **IPSec/IKEv2:** DNS override is **not** available — Apple's `NEVPNProtocolIKEv2` exposes no per-tunnel DNS API. Use WireGuard/AmneziaWG/OpenVPN if you need a custom resolver.

---

## Encrypted Backup

Settings → **Backup & Restore**. Export an AES-256-GCM encrypted backup (PBKDF2-HMAC-SHA256, 100k iterations) of your connections, pools, network rules and settings, protected by a passphrase you choose. **Cross-platform:** a backup made on iOS restores on the Android and Desktop clients and vice-versa (identical envelope + key derivation). There is no recovery if you forget the passphrase.

---

## Home-Screen Widgets

Add a Privycs widget from the iOS widget gallery (long-press the home screen → **+**). Two sizes, mirroring the Android widget:

- **Connect (small)** — a single connect disc. Tap it to **connect or disconnect right on the home screen**, no app launch. The disc shows the active protocol and turns teal when connected.
- **Status (medium / large)** — the connect disc plus the active server (flag + country), the protocol pills, and a live **download / upload sparkline** with totals.

The widgets are interactive (iOS 17+):

- **Tap the disc** → toggles the tunnel in place (reconnects/disconnects the last-used connection).
- **Tap a protocol pill** on the Status widget → **switches protocol in place** between WireGuard, AmneziaWG and OpenVPN without opening the app. IPSec opens the app instead (it uses a different system VPN path that can't be driven from a widget).

Status is read from a shared App-Group snapshot the app and tunnel keep up to date, so the widget stays correct even when the app isn't running.

---

## Privacy

No accounts, no analytics, no tracking, no ads. Your configs, keys, gateway URL/API key and rule lists stay in the app's encrypted on-device storage (iOS Keychain + App Group) and are never transmitted to us. Wi-Fi SSID/BSSID values are evaluated only locally for your rules. Full details: **[iOS App Privacy Policy](/docs/ios-client-privacy)**.

---

## Pro

A one-time in-app purchase (StoreKit) unlocks the Pro features, or redeem a cross-platform license key (the same ed25519 key works on Android, Desktop and iOS). Outside Pro features the client is gateway-agnostic — it imports and runs any standards-compliant `.conf` / `.ovpn` / `.sswan`.

---

## iOS platform limits (honest)

iOS is more locked-down than Android; these are real platform constraints, not missing work:

- **IPSec DNS override** — not possible (`NEVPNProtocolIKEv2` has no DNS API). WG/AWG/OVPN are fine.
- **Wi-Fi SSID/BSSID rules** — require the Access-Wi-Fi-Information capability and the app in the foreground to read the current network. Network-type/any rules always work.
- **Background pool rotation & tunnel-health** — best-effort. iOS runs background tasks opportunistically (no precise timer like Android's AlarmManager), so rotation/health are reliable in the foreground and "eventually" in the background.
- **Per-app VPN** — not offered (Apple restricts per-app VPN to MDM-managed devices). Use split-tunnel bypass CIDRs on pools instead.

Everything else — multi-protocol, pools, on-demand network rules, DNS override (WG/AWG/OVPN), encrypted cross-platform backup, IPv6 leak killswitch — is at parity with the Android and Desktop clients.

---

## Version Compatibility

| Privycs VPN iOS Version | Min iOS / iPadOS | Devices | Distribution |
|-------------------------|------------------|---------|--------------|
| v1.0.8 | iOS / iPadOS 17 | iPhone, iPad | TestFlight (App Store pending) |

Older iOS versions (below 17) are not supported due to the SwiftUI and NetworkExtension features the app relies on.

---

## What's New

The iOS client is in **TestFlight beta** (version space `v1.0.8-beta.x`). It shares its protocol engines, wire formats and encrypted-backup schema with the Android and Desktop clients, so configs and backups move between all three. Recent builds:

- **v1.1.6.13** — **A hint when the App Store has a newer version.** Once a day, while the app is open, it asks www.privycs.com which version is current and shows a button to the App Store if yours is older. It can be switched off in Settings → About, and sends nothing about you or your device. During the TestFlight phase you will not see it: TestFlight announces updates itself.
- **v1.1.6.12** — **Licences in full, and a smaller WireGuard library.** Settings → Open Source Licenses now shows the complete licence text and the source address of every component; the Apple TV app has this page too (Settings → Open-source licenses). The library for WireGuard and AmneziaWG contained Xray, a program that Privycs never used. It is no longer built in.
- **v1.1.6.11** — **Switching protocols while connected.** Tapping another protocol while the VPN was on could take long or fail, mostly on the Mac, while disconnecting first worked. The app started the new connection before the old one had ended, so the start got lost and it went through your other servers and protocols. It now waits for the old one to end. You can also choose another protocol while the app is still connecting, and network rules no longer step in during a switch. As with disconnecting by hand, there is a short moment without VPN between the two connections.
- **v1.1.6.10** *(Apple TV)* — **Crash reports and the Diagnostic ID on Apple TV.** Settings now has the same switch as on iPhone, iPad and Mac. It is off until you turn it on, and then sends a technical report to our own server in Germany when the app fails. The **Diagnostic ID** below it tells us which reports are yours: give it to support. Restoring a backup from another device does not change the switch.
- **v1.1.6.9** — **Host names again.** With OpenVPN, the Connect screen showed the server's IP address since v1.1.6.8. It now shows the host name and port from your profile, as it does for WireGuard; with several servers in a profile, the one that answered. **IPSec:** the server is now also shown when the system started the connection or the app was restarted.
- **v1.1.6.8** — **New OpenVPN engine.** OpenVPN connections now run on the current OpenVPN 3 core with OpenSSL 3.5, which gets security updates. **IPv6:** if the server has none and the kill switch is on, IPv6 is blocked so that it cannot go around the tunnel. **Network change:** the app connects again at once when you move between Wi-Fi and mobile data. **Ended by the server:** the tunnel no longer looks connected when the server has ended it for good. **Old servers:** a server that only offers outdated encryption such as Blowfish, or a certificate with a short key or an old signature, is refused with a message that says so. The app is now licensed under GPL-3.0 as a whole.
- **v1.1.6.7** *(Mac)* — **Switch between IPSec connections without an administrator password.** macOS has one place for IPSec, so every switch writes the profile again. Until now the certificate was written along with it, which needs an administrator. It is now stored once in your login keychain and the profile only refers to it. macOS can ask once per certificate whether the key may be used: choose **Always Allow**.
- **v1.1.6.6** *(Mac)* — **No more password questions on every connect.** **OpenVPN:** macOS asked for the keychain password because the tunnel reads your profile from a place that belonged to the app alone. Your profiles, pools, API key and license now move to a keychain that both share; this happens by itself. **IPSec:** the Mac app wrote the IPSec profile and its certificate to the keychain each time, even when you connected with another protocol. It now reuses the saved profile. macOS can still ask the first time, when you switch between IPSec connections, when a certificate is renewed, or when you change the kill switch or network rules. If the window offers **Always Allow**, choose it.
- **v1.1.6.5** — **The gateway list can be cancelled.** **Mac:** the list of gateway configurations had no visible button to close it. There is now a **Cancel** button next to the search field, and the Escape key closes this and the other dialogs. **iPhone and iPad:** the button at the top is now called **Cancel**. Cancelling also stops a running download.
- **v1.1.6.4** — **Choose the protocol before you connect.** The protocol buttons on the Connect screen were only visible during a connection. Now they are always there, as on Android and desktop. **Mac:** the app is called "Privycs VPN" in the Applications folder, the Dock and the menu bar instead of "PrivycsVPNmacOS".
- **v1.1.6.3** *(Mac app only)* — **WireGuard, AmneziaWG and OpenVPN connect on the Mac.** The Mac App Store app looked for its VPN component under the name used by the iPhone app and never found it, so these three protocols could not connect. iPhone, iPad and Apple TV were not affected.
- **v1.1.6.2** — **Backups from the desktop app can be restored, and a tidier Mac app.** Backups made with the desktop app and backups made on a phone, tablet or in the Mac App Store app use different formats, and until now neither side could read the other's file. Now they do, including pools and network rules. The kill switch keeps the setting of the device you restore on. **Mac:** one typeface in readable sizes, clear cards and buttons on every screen, input fields that no longer wrap, dialogs with a proper size, and visible buttons to delete and reorder entries. "Open Settings" for Wi-Fi rules now opens the location settings; it did nothing before. Missing logos are back, and texts that only existed in English are translated (some of them on iPhone and iPad, too).
- **v1.1.6.1** — **Your crash reports, under your control.** Crash reports stay off unless you switch them on. New in Settings: the **Diagnostic ID** that your reports carry. Copy it and send it to support so we can find your reports, or delete them on request. Restoring a backup no longer changes the crash report setting; you decide that on each device. The Apple TV app no longer shows a crash report switch: it never sent any reports. The apps are now built with Apple's current SDK (Xcode 27).
- **v1.1.5.136** — **OpenVPN profiles that need a user name and password now work.** Until now such a profile stayed on "Connecting" forever. The app now asks for the login before it connects. Saving it is optional, and you can change it later. If the server rejects it, the app says so and asks again; automatic connections never repeat a rejected login, so your account does not get locked. For a pool you enter it once for all servers. One-time codes (OTP/2FA) are not supported. On-Demand and the widget need a saved login. Apple TV has no OpenVPN and is not affected.
- **v1.1.5.135** — **Certificate warnings no longer stay after the problem is solved.** When you replaced, re-imported or deleted a profile, the warning about its expired certificate could remain for up to an hour although the connection worked again. It now goes away right after the change. If a connection holds several profiles of the same protocol, the warning also names the one it is about, and it can be dismissed.
- **v1.1.5.134** — **The app now fetches renewed certificates by itself.** OpenVPN and IPSec profiles contain a certificate with an end date; once it has passed, the server silently refuses the connection. The gateway renews certificates 30 days ahead, but until now you had to import the new profile yourself. For profiles pulled from your Privycs gateway the app now does this on its own (a Pro feature; gateway version 0.9.6.144 or newer). Only the certificate and its key are replaced, all your settings stay, and a running connection is not interrupted: the new certificate is used from the next connect. If the gateway cannot be reached or refuses, the old profile stays and the app tells you why. **For everyone:** the app warns 7 days before a certificate ends, and an expired one is now reported with its date instead of a timeout. On a Mac, IPSec certificates are covered from macOS 15 on. **Also changed:** on mobile data, iOS can report an unchanged network every few seconds, and WireGuard and AmneziaWG opened a new connection socket each time. Unchanged reports are now ignored for up to a minute, which should save battery; real network changes still take effect at once.
- **v1.1.5.127** — **Post-quantum protection for IPSec now actually works on iPhone, iPad and Mac.** When your gateway marks an IPSec interface as quantum-safe, it issues a pre-shared key (RFC 8784) that is mixed into the key exchange, so traffic recorded today cannot be unlocked later by a quantum computer. The server *requires* that key — it turns away any client that cannot present it, which is why such an interface simply would not connect from an Apple device. Two separate things were wrong, and both are fixed. **First, the key never arrived at all:** the gateway writes it inside the profile's `local` section, and this app looked for it one level further out, so every quantum-safe profile looked to the app like an ordinary one. **Second, the app assumed Apple offered no way to use it** — Apple's VPN stack has in fact supported it since iOS 18 and macOS 15, and that support is now used. The key itself is stored in the Keychain rather than in the app's own files. **On iOS 17 and older, or macOS 14 and older, the app now says what is wrong** — "This interface requires post-quantum protection (PPK), which needs iOS 18 or newer" — instead of failing with an authentication error that pointed you at your certificates. If your gateway rotates the key, the app picks up the new one on the next connect. Ordinary IPSec connections, and the other three protocols, are untouched. Apple TV is not affected: it does not run IPSec. Android has had this since the feature shipped.
- **v1.1.5.124** — **"Detect MTU" said "no reply even at the smallest size" on every iPhone, iPad, Mac and Apple TV. Fixed.** The measurement never worked on Apple devices, and the error it showed sent you looking for a network problem that was not there. Apple's systems hand a received network packet back in a slightly different shape than Android's do — with an extra header in front — and the app was reading the reply at the wrong position, so it discarded every answer it got and concluded nothing had come back. The reply is now read correctly on both layouts. **While fixing it, a second thing was made safe:** the measurement depends on the system refusing to split up oversized probe packets, and Apple does not document whether that request is honoured for this kind of packet. If it is not, every size would appear to pass and the app would hand you an invented number to pin. It now sends one deliberately oversized packet first as a control: if that one comes back, the app says the measurement is not possible on this device and asks you to enter a value by hand, rather than reporting a figure it cannot stand behind. Entering MTU values by hand was never affected. **The MTU editor was also redesigned on iPhone, iPad and Mac.** The four protocols now sit in one framed list with their own brand logos instead of four borderless boxes stacked on top of each other, the number fields are right-aligned and clearly bordered, and a value outside the accepted range is marked on the field itself rather than in a note underneath that left you guessing which of the four it meant. IPSec no longer shows an input box it cannot honour — the reason now sits in its own row instead of as a footnote that had to repeat the protocol name, and the three stacked grey hints below the fields are one short line. A measurement result appears as a single highlighted card with the "use this value" action in it.
- **v1.1.5.123** — **Build fix — this is the release that actually delivers the MTU override to iPhone, iPad and Mac.** The v1.1.5.122 build failed to compile for those three (Apple TV built fine and already has the feature, which is why it shows the older version number). The cause was a plain source-level mistake on our side, found by the build and fixed. The feature described below is unchanged and reaches you here.
- **v1.1.5.122** — **Per-protocol MTU override — with a one-tap measurement.** You can now pin the tunnel MTU yourself, separately for WireGuard, AmneziaWG, OpenVPN and IPSec, at three levels: globally in Settings, per connection, and per pool (the most specific one wins). This is the knob for the symptom where a tunnel looks connected but large packets never arrive — pages that load halfway, SSH that freezes mid-session, downloads that stall at a fixed point. The value is kept per protocol on purpose rather than one number per connection: the MTU that works depends on the packet overhead of the protocol as well as the path, and that overhead differs by 40 bytes and more between them, so a single number would be wrong for most of them. Two endpoints of the same gateway on the same protocol share the value, which is almost always what you want. **An empty field means inherit, not a default** — the server's own value stays in force until you type something, and clearing a field hands control back. Accepted range is 1280 to 1500; 1280 is the floor IPv6 requires, and anything above 1500 cannot help on a normal connection, so values outside it are refused rather than quietly rounded. **And you do not have to guess.** With a tunnel up, "Detect MTU" measures the largest packet that actually survives the tunnel — it sends probe packets that are forbidden from being split up and narrows the size down by halving, then offers the result for the protocol you are connected with. If the measurement runs into the tunnel's current MTU rather than a limit of the network, it says so, because then the real ceiling may be higher than what it found. The override travels in backups, so it survives a restore and moves between platforms. **One platform limitation worth naming:** the field does not apply to IPSec on any Apple device. IKEv2 runs through the system's own VPN stack, which exposes no MTU setting — so rather than accept a number that would silently do nothing, the IPSec field is shown greyed out with the reason. WireGuard, AmneziaWG and OpenVPN work on iPhone, iPad and Mac; on Apple TV, which only runs WireGuard and AmneziaWG, just those two are offered.
- **v1.1.5.120** — **Android parity pass: backups, protocol pills, pool rotation.** **(1) A backup made on Android or Desktop no longer restores as factory settings on iOS.** The settings block of a backup is written by every platform with the keys that platform knows; iOS refused the whole block when a key it expected was missing and quietly fell back to defaults, so DNS override, gateway URL, theme, auto-tunnel and the tunnel-health values were all lost on restore — with no error shown. Each value now falls back on its own, and the three settings iOS did not store (Connect-on-Demand, onboarding state, keep-monitor-alive) are carried through untouched, so a backup survives a round trip in either direction. **(2) Tapping a protocol pill on the Connect screen now switches straight away** when that protocol has a single config, instead of always opening the picker; with several configs the picker opens and shows only that protocol's configs rather than every config of the connection — matching Android. **(3) Pool rotation checks the next server before it drops the current one.** Rotation used to tear down a working tunnel and only then discover the next member was unreachable, leaving you offline until a retry found a live one. The next candidate is now probed first (a plain name lookup, two seconds at most); an unreachable one is skipped and remembered, and if no candidate answers, the existing tunnel simply stays up. The same check runs before the first connect of a pool, which also saves a doomed connect attempt. **(4) Round-robin rotates across regions again.** The setting is region round-robin, but iOS walked a single global list, so it kept coming back to the same region and re-used the same exit far sooner than Android did. It now advances region by region with its own position per region. Geo-nearest uses the same region table as Android, so both platforms group servers identically. **(5) After a network rule disconnects the VPN**, a five-second hold prevents an immediate reconnect while the Wi-Fi state settles — the guard Android already had.
- **v1.1.5.110** — **Search box for the gateway config list.** Pulling configs from the gateway used to mean scrolling an unfiltered list — painful with a Pro account that carries a hundred or more. There is now a search field above the list, wherever gateway configs are shown: when creating a connection, when adding another protocol to an existing one, and on the Apple TV config screen. It matches on both the config name and the interface name, since peer names are often near-identical ("laptop", "laptop-2") and the interface name is what actually tells them apart. **Also fixed: the gateway list could shuffle its own rows.** With many configs, scrolling the list swapped entries around, showed the wrong details on a row, and made rows disappear or appear twice. The gateway numbers its configs per protocol, so an IPSec and an OpenVPN config both numbered 2 are normal — but the list treated that number as the row's identity, so those rows were indistinguishable to it. Rows are now identified per protocol. The same mix-up put the "imported" checkmark on every config sharing a peer name (the same peer usually exists as WireGuard, OpenVPN and IPSec), and on Apple TV it could resolve a selection to the wrong config entirely — pick OpenVPN, connect IPSec.
- **v1.1.5.109** — **Live speed readout no longer flickers between 0 B/s and a spike.** The Traffic figure jumped between 0 B/s and an implausibly high value about once a second even while a steady download was running. Nothing was wrong with the tunnel — only the way the speed was derived. Three separate causes, all fixed: a refresh triggered by the interface (opening a screen, switching protocol) re-read the byte counters milliseconds after the regular one-second sample, saw no new bytes and reported 0 B/s; a brief dip in the counters (normal during a key renegotiation) was taken as the new starting point, so the next honest reading was billed all the catch-up bytes at once and showed as a spike; and a genuine counter reset could leave the readout stuck at 0 until the next disconnect. The speed is now sampled on a single cadence, ignores transient counter dips while still recovering from real resets, and reads steady. On iPhone, iPad, Apple TV and Mac there was a fourth cause: the tunnel process publishes its counters on its own one-second timer while the app read them on another, so the app regularly re-read the same numbers (0 B/s) and then billed two of the tunnel's intervals to one of its own (double value). The app now times the speed by when the tunnel actually sampled the counters, so the two timers can no longer beat against each other.
- **v1.1.5.101** — **Connect screen shows the protocol pill even for single-protocol connections (iPhone / iPad / Apple TV / Mac).** Previously the protocol badge row only appeared when a connection bundled two or more protocols, so a setup with only WireGuard connections showed no protocol pill at all — unlike Android and Desktop, which always show it. iOS now matches: the badge row appears for any standard connection, showing the active protocol (and still opening the picker when a protocol has multiple endpoints/configs).
- **v1.1.5.100** — **Coordinated all-platform rebuild — version alignment.** iOS, Apple TV, Mac (App Store), Android and Desktop now share one version (1.1.5.100), all rebuilt from scratch. No new iOS features vs the previous beta — this re-ships the latest fixes (real kill switch, cross-platform backup, crash reporting) on the aligned version.
- **v1.1.5.x (latest beta)** — **Real kill switch, reliable cross-platform backup, crash reporting back on.** The **Kill Switch** is now a true OS-level block: with it on, all traffic is forced through the tunnel and iOS/macOS **drop** any traffic when the tunnel is down or still reconnecting — nothing leaks onto the open network (your local network stays reachable). Encrypted **backups now round-trip losslessly** with the Android and Desktop apps — the "last connected" time and active protocol are written in the shared format, so an iOS backup restores on Android (and vice-versa) without errors or lost fields. Anonymous, **opt-in crash reporting** (self-hosted, PII-redacted, default off) is re-enabled after the Xcode 26 toolchain migration. The **Apple TV and Mac (App Store)** builds were rebuilt to pick up the backup fix too. **Kill-switch update fix:** installing a new build with the kill switch on no longer strands connectivity — previously the new VPN engine was blocked out while the system kept blocking all traffic and the auto-reconnect raced the app (so the reconnect wouldn't take). The app now detects the update on launch, clears the stale block + reconnect race first, and a clean reconnect re-arms the kill switch.
- **v1.1.5** — **Security & stability hardening (production-readiness pass).** The home-screen widget no longer keeps VPN configuration (which can include WireGuard/OpenVPN private keys) in unencrypted shared storage — it now reads the config from the Keychain at the moment you switch protocols. Plus: a guard so a quick double-tap can't start two overlapping connects, an OpenVPN connect-timeout so a stalled negotiation can't wedge the tunnel, and small localization/cleanup fixes. No user-facing behaviour change.
- **v1.1.4** — **Home-screen widget shows the real protocol logos.** The widget's connect button and the protocol-switch pills previously used generic system symbols; they now render the actual WireGuard / AmneziaWG / OpenVPN / IPSec brand logos (template-tinted: white when connected, grey when idle), matching the in-app Connect button and the Android widget. Two remaining pool-import hints were also localized into all six languages. Shipped alongside the coordinated Android and Desktop v1.1.4. (Earlier in the 1.1.3.x beta line: IPSec connect + traffic-counter fixes, single-active-VPN enforcement, and connection-delete cleanup across the apps.)
- **v1.1.3** — **Pool fixes + automatic protocol failover.** Three fixes: **(1)** On iOS 15, importing a VPN pool — individual configs or a `.zip` archive — failed silently: the file picker dismissed the pool dialog instead of returning the files, so nothing could be saved. The picker now coexists with the dialog and the import completes. **(2)** When you had only a VPN pool and no single connection, tapping Connect did nothing and iOS never showed the "Add VPN Configurations" permission prompt — the pool is now selected by default so Connect works (all iOS versions). **(3)** **Automatic protocol failover:** a connection that holds several protocols now tries them in order and falls over to the next if a tunnel doesn't establish within a few seconds (single-protocol connections behave exactly as before, and pools keep their own member rotation). Shipped alongside Android v1.1.3.
- **v1.1.2** — **Smart Decision Engine: adaptive scoring + roaming awareness, plus an iOS-15 fix for adding pools & connections.** With Automatic protocol selection on, the engine now learns per-network — a protocol that keeps failing to come up on the current network is demoted on the next attempt (an in-memory per-network success/fail score, reset when the network changes) — and promotes IPSec on cellular so the tunnel rides through network changes via MOBIKE. It also fixes a bug on **iOS 15** where the **Save / Cancel buttons didn't appear** when adding a VPN pool or a connection, so "Save" seemed to do nothing — including importing a pool from a `.zip` archive. Manual protocol selection (engine off) is unchanged. Shipped alongside Android and Desktop v1.1.2.
- **v1.0.8.9** — **Apple TV (tvOS) app — first TestFlight beta.** Privycs now runs on Apple TV: a focus/remote-based living-room app (**WireGuard & AmneziaWG only** — IPSec and OpenVPN aren't supported on tvOS) that pulls your configs from a Privycs gateway. It's a **Universal Purchase** — the same App Store record as the iPhone/iPad app, so a TestFlight tester finds it on Apple TV under the same app (open TestFlight *on the Apple TV*, signed in with the tester Apple ID). Since a TV has no camera, you enroll with your **gateway URL + access token** (a phone "link this TV" code flow is on the way). *Early beta:* the app icon is a placeholder and it hasn't been hardware-tested yet.
- **v1.0.8.3** — **Home-screen widgets — with an in-place toggle *and* protocol switch.** Two widgets: a compact one-tap **Connect** disc (small) and a **Status** widget (medium/large) showing the active server with its flag, the protocol pills and a live download/upload sparkline. Both are interactive — tapping the disc connects/disconnects right on the home screen (no app launch), and on the Status widget you can **switch protocol in place** between WireGuard, AmneziaWG and OpenVPN (IPSec opens the app, since it uses a different system VPN path). Also in this build: the **On-Demand master toggle now defaults OFF**, so a fresh install connects the moment you tap Connect — previously, with the toggle on but no rules yet, on-demand could block the manual connect until you added a rule. The **backup-restore error** now tells a wrong passphrase apart from a backup that decrypts but is from a newer/incompatible version, **country names are localized** to your app language, and a **full localization pass** moved the last hard-coded English strings (status pills, pause labels, the Backup and Gateway screens, …) into all six languages.
- **v1.0.8.1** — **Connect-screen protocol pills are now a single swipeable row.** With the full protocol names shown (1.0.8), a connection with several protocols wrapped the pill row onto two lines; it's now one horizontally-scrollable row you swipe left/right, matching the Android app.
- **v1.0.8** — **First 1.0.8 release — the whole beta cycle, shipped.** Headline: a major **On-Demand & Network Rules** overhaul — iOS evaluates your Wi-Fi/SSID rules in the background, **top-rule-wins** priority, rule edits apply **immediately**, no more network-state flapping, a kill-switch-aware **Pause**, and the rules screen **fully localized** in 6 languages (with a Location prompt + a clear warning, since iOS only reveals the Wi-Fi name once Location is granted). Plus a **native iPad layout** (left sidebar + detail pane), **Connect-screen polish** (full protocol-name pills, endpoint host, active-only brand colour), bundled **offline IP→country flags**, in-app **Help** doc links that open correctly, and reliability fixes from device testing (tunnel-health, instant Logs, backup restore, a crash on first on-demand connect). Same protocol engines, wire format and encrypted backup as the Android & Desktop clients. Per-beta detail below.
- **v1.0.8-beta.31** — **On-Demand rule edits take effect immediately.** Toggling, adding, deleting or reordering a rule now applies to the current network right away and re-arms the background on-demand profile — previously, re-enabling a "this Wi-Fi → no VPN" rule correctly showed *Disconnect* in the live evaluation but didn't tear down the connection that was already up (and reorder/delete only took effect on the next network change). Now any rule change reconciles the live tunnel and the background rules together.
- **v1.0.8-beta.30** — **Native iPad layout + Connect-screen polish.** On iPad the app now uses a real split layout — a left sidebar (Connect / Configs / Add / Settings / Help) with the selected screen shown beside it — instead of a scaled-up iPhone view. On the Connect screen, only the protocol that will actually be used is shown in its brand colour; the others are greyed out, matching the Android app.
- **v1.0.8-beta.16–28** — **On-Demand & Network Rules — major reliability overhaul.** On-Demand now follows the proven WireGuard-app model: iOS itself evaluates your rules in the background. Wi-Fi-name (SSID/BSSID) matching needs Location permission, so the app now asks for it and shows a clear warning (with an *Open Settings* button) when a Wi-Fi-name rule can't work without it. **Rule order is honoured top-down** — the first matching rule wins, so an exception like "this Wi-Fi → no VPN" above a catch-all "any → connect" now correctly keeps the VPN off on that network. The network-state indicator no longer flaps, the live-evaluation card shows the actual decision the engine takes (*Connect* / *Disconnect* / switch target), and the whole On-Demand & Network Rules screen is fully translated in all six languages. **Pause** now lets traffic flow normally (no kill-switch block). Several stability fixes from device testing along the way, including a crash on first on-demand connect.
- **v1.0.8-beta.15** — **Reliability pass from device testing.** Tunnel-health no longer gets stuck on "Recovering": live tunnel traffic now counts as a healthy signal on its own, so an unreachable or mis-typed health-probe target can't drag an actively-working tunnel down; the ping target is saved as you type (not only on Return) and any accidental `:port` is stripped. **Backup restore** now re-applies everything in the file and reports the real totals — it previously said "Restored 0" when the data was already on the device. The **Connect-screen target picker** shows *all* of a connection's protocols (brand logos), not just the active one. The **Logs** screen loads instantly again (it now reads off the main thread and shows the newest entries with a "Load earlier entries" button) — a large log used to freeze the view. Each config on the **Configs** screen gets an explicit delete (×). The gateway-download list shows the interface **and** the assigned VPN IP, connection names are derived from the filename exactly like Android, and the "Gateway configured" status label is now translated.
- **v1.0.8-beta.14** — **Full localization — the app speaks 6 languages.** English, German, Spanish, French, Italian and Portuguese, switchable inside the app under *Settings → Language* and applied instantly across the whole UI **including the bottom tab bar**, no restart. Translations are taken from the Android app for a 1:1 match. Also: the **Configs** screen now shows one badge per config with its server (the ×N grouped count lives on the Connect screen), the Connect screen was tightened so the tunnel-health pill is visible without scrolling, and tunnel-health is now foreground-accurate (no false "degraded" after the app was in the background).
- **v1.0.8-beta.13** — **Connect-screen polish.** The connection/pool picker at the top is always usable — even while connected — and switching target now disconnects the old and connects the new in one step. Protocol pills appear only for a standard connection with more than one protocol (never for a pool, which has its own card). The endpoint detail reads `host:port`, pills are logo-only in their brand colour, the failover-order list shows the protocol logos, *Settings → Version* shows the build number, and the **Kill Switch** is now a real toggle.
- **v1.0.8-beta.12** — **Feature-parity batch.** Added the Tunnel-Health settings (mode / target / interval / threshold), a re-orderable Protocol-Failover order, manual **Pause / Resume**, a DNS preset picker with a "Test DNS" button (global / per-connection / per-pool), in-app Help that renders the live guide, and the **"Create a VPN pool"** entry in the Add tab.
- **v1.0.8-beta.11** — **First full-feature TestFlight build.** Multi-protocol (AmneziaWG / WireGuard / OpenVPN / IPSec) with AmneziaWG built in, VPN pools with rotation and geo-nearest selection, On-Demand & Network Rules with per-SSID/BSSID matching, encrypted cross-platform backup, the always-on IPv6-leak killswitch, gateway pull and QR import.
- **v1.0.8-beta.1** — Initial TestFlight beta: SwiftUI app on Apple's NetworkExtension, the four protocols, file/QR import and the connection/pool model.
