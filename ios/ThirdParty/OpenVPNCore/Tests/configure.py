#!/usr/bin/env python3
"""Applies the network settings of the client to tun0."""
import json, subprocess, sys

net = json.loads(sys.argv[1])
def ip(*args):
    subprocess.run(["ip", *args], check=True)

ip("addr", "flush", "dev", "tun0")
if net["mtu"]:
    ip("link", "set", "tun0", "mtu", str(net["mtu"]))
ip("link", "set", "tun0", "up")
for a in net["addresses"]:
    ip("addr", "add", f'{a["address"]}/{a["prefix"]}', "dev", "tun0", *(["nodad"] if a["ipv6"] else []))
for r in net["routes"]:
    ip("-6" if r["ipv6"] else "-4", "route", "replace", f'{r["address"]}/{r["prefix"]}', "dev", "tun0")
