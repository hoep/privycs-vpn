# Licences of the desktop app

The app is free software under **GPL-3.0** (`../LICENSE`). Everything by others
that is built in is listed with its full text under Settings > Open-Source
Licenses; `licenses/generate.py` collects it, and CI checks that the list is
complete and that nothing by others is under GPL, LGPL or AGPL.

- **OpenVPN, strongSwan, WireGuard tools:** not included, started as separate
  programs if they are installed.
- **Country database:** IP to Country Lite by db-ip.com (CC BY 4.0). Up to v1.1.6.9
  it was GeoLite2 by MaxMind, which has terms of its own.
- **Fonts:** Inter and Fira Code (OFL-1.1), included. Up to v1.1.6.9 they were
  loaded from Google at every start.
- **Wintun (Windows):** `wintun.dll` is not free software. Its licence allows
  passing it on with a program that uses it only through its published interface,
  which is what we do. It must stay unchanged.

## Additional permission under GPLv3 section 7

If you modify this Program, or any covered work, by linking or combining it with
Wintun (`wintun.dll`) by WireGuard LLC, or a later version of it, the copyright
holder of this Program grants you additional permission to convey the resulting
work.
