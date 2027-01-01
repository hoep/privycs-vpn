# Lizenz-Strategie & Third-Party-Dependencies

Der Privycs VPN iOS/macOS/tvOS-Client ist **Freie Software** unter **GPL-3.0**,
wie der Android- und der Desktop-Client, mit einer Zusatzerlaubnis für den App
Store (`EXCEPTIONS.md`). Der vollständige Quellcode ist öffentlich:
https://github.com/hoep/privycs-vpn

> **Bis v1.1.6.7** war die App als Ganzes AGPL-3.0, weil sie den
> AGPL-3.0-lizenzierten `OpenVPNAdapter` enthielt (Text dazu:
> `LICENSE.AGPL-3.0.txt`). Seither nutzt sie den OpenVPN-3-Core direkt, über
> eine eigene Anbindung in `ThirdParty/OpenVPNCore`. Der Core steht wahlweise
> unter MPL-2.0 oder AGPL-3.0; wir nutzen ihn unter **MPL-2.0**.

> **Bis v1.1.6.11** (Apple TV: v1.1.6.10) steckte in der WireGuard-Bibliothek
> ungenutzt auch Xray samt `sagernet/sing` und `sing-shadowsocks` (GPL-3.0 von
> Dritten, ohne App-Store-Erlaubnis). `scripts/patch_wireguard_path_updates.py`
> baut das seither aus und bricht den Build ab, wenn ein unbekanntes Go-Modul
> dazukommt.

## App-Store-Kompatibilität

Apples App Store EULA fügt Restriktionen hinzu, die mit GPL-3 §6/§10 ("no
further restrictions") kollidieren (historischer VLC-Precedent).

1. **Eigener Code**: Als alleiniger Copyright-Holder gewährt Privycs die
   App-Store-Distribution über §7 (`EXCEPTIONS.md`).
2. **Drittkomponenten**: keine davon steht unter GPL oder AGPL, also braucht
   keine eine solche Erlaubnis.
3. **MPL-2.0 (OpenVPN-3-Core)**: erlaubt das Einbinden in ein größeres Werk
   unter anderer Lizenz (§3.3). Pflicht ist, den Quellcode der MPL-Dateien
   zugänglich zu machen. Wir ändern keine davon; Version und Prüfsumme stehen in
   `Scripts/build-openvpn-xcframework.sh`.

## Dependency-Stack mit Lizenzen

### Core Framework

| Package | Lizenz | Quelle | Zweck |
|---|---|---|---|
| GRDB.swift | MIT | https://github.com/groue/GRDB.swift | SQLite ORM für Pool-Mitglieder |
| swift-crypto | Apache 2.0 | https://github.com/apple/swift-crypto | ed25519 license-key verify |

### Tunnel (Network Extension)

| Package | Lizenz | Quelle | Zweck |
|---|---|---|---|
| WireGuardKit (Fork von Amnezia, ohne Xray) | MIT | https://github.com/amnezia-vpn/amneziawg-apple | WireGuard-Protokoll |
| Go: Laufzeit, `x/crypto`, `x/net`, `x/sys` | BSD-3-Clause | https://go.dev | für amneziawg-go und Engine |
| amneziawg-go | MIT | https://github.com/amnezia-vpn/amneziawg-go | AmneziaWG (= WG + Obfuskation) |
| OpenVPN 3 Core | MPL-2.0 (Wahl aus MPL-2.0 OR AGPL-3.0) | https://github.com/OpenVPN/openvpn3 | OpenVPN-Protokoll |
| OpenSSL | Apache 2.0 | https://github.com/openssl/openssl | TLS und Verschlüsselung für OpenVPN |
| Asio (mit den Patches aus OpenVPN 3) | BSL-1.0 | https://github.com/chriskohlhoff/asio | Netzwerk-E/A für OpenVPN |
| LZ4 (nur `lib/`) | BSD-2-Clause | https://github.com/lz4/lz4 | Kompression für OpenVPN |

### UI / Storage / Telemetry

| Package | Lizenz | Quelle | Zweck |
|---|---|---|---|
| sentry-cocoa | MIT | https://github.com/getsentry/sentry-cocoa | Crash-Reporting (Backend: self-hosted Bugsink) |
| StoreKit 2 | Apple | (system framework) | In-App Purchases für Pro-Tier |
| swift-asn1, BoringSSL (über swift-crypto) | Apache 2.0 | https://github.com/apple/swift-crypto | Kryptografie |
| ZIPFoundation | MIT | https://github.com/weichsel/ZIPFoundation | Import von .zip |
| Inter, Fira Code | OFL-1.1 | https://github.com/rsms/inter, https://github.com/tonsky/FiraCode | Schriften |
| IP to Country Lite | CC BY 4.0 | https://db-ip.com/db/lite.php | Länder zu Servern |
| swift-collections | Apache 2.0 | https://github.com/apple/swift-collections | OrderedSet etc. für Pool-Logik |

## Lizenz-Klassen-Politik (für neue Dependencies)

- **MIT / Apache-2.0 / BSD / MPL-2.0** = unbedenklich (permissiv bzw. schwaches,
  datei-basiertes Copyleft) — kombinierbar, App-Store-unkritisch.
- **GPL-3.0** = ok für eigenen Code; App-Store via `EXCEPTIONS.md` (§7).
- **AGPL-3.0 und GPL-3.0 von Dritten** = vermeiden. Beides würde die ganze App
  mitbestimmen, und für den App Store fehlt uns die §7-Erlaubnis der Autoren.
- **GPL-2-only ohne linking exception** = vermeiden (nicht mit der GPL-3
  der App kombinierbar). Daher weiterhin NICHT: canonical OpenVPN 2.x,
  ics-openvpn, strongSwan, wg-quick — auf iOS via WireGuardKit / OpenVPN-3-Core /
  Apple-NEVPNManager-IKEv2 gelöst.

## Compat-Layer-Code

Der iOS-spezifische **OpenVPN 2.x → 3.x Config-Preprocessor** in
`Core/Sources/PrivycsCore/OVPNCompat/` ist Eigen-Code unter GPL-3 (Teil des
Privycs-Clients). Strippt Direktiven, die in OpenVPN3 nicht verfügbar sind
(`script-security`, `up`/`down`, `plugin`) und normalisiert deprecated Optionen.

## Audit-Trail

Bei jeder neuen Dependency:

1. Lizenz prüfen — `cat ${DEP}/LICENSE` oder Repo-Root (NICHT aus dem Kopf).
2. Diese Datei updaten — Tabelle ergänzen.
3. Lizenz-Klasse gegen die Politik oben prüfen.
4. Lizenztext nach `Core/Sources/PrivycsCore/Resources/licenses/` legen und in
   `Core/Sources/PrivycsCore/OpenSourceComponents.swift` eintragen. Die Apps
   zeigen beides an.
5. Auch indirekte Abhängigkeiten ansehen (`go list -deps`, `Package.resolved`).
