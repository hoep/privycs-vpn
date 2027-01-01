#!/usr/bin/env python3
"""Connects the client to OpenVPN servers of every kind we support, in Docker.

  run-tests.py CLIENT-BINARY [NAME...]

CLIENT-BINARY is client.cpp linked with the wrapper. All tests run at once,
each client in a container of its own.
"""
import concurrent.futures, os, re, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
IMAGE, NET, SERVER = "pvovpn-test", "pvovpn-test", "pvovpn-test-server"
S4, S6 = "172.31.77.2", "fd00:77::2"

def sh(*args, check=True, **kw):
    r = subprocess.run(args, capture_output=True, text=True, **kw)
    if check and r.returncode:
        sys.exit(f"{' '.join(args)}\n{r.stdout}{r.stderr}")
    return r.stdout

PKI = r"""
set -e; cd /work
ca() { openssl req -x509 -newkey rsa:2048 -nodes -keyout $1.key -out $1.crt -days 30 -subj "/CN=$1" 2>/dev/null; }
cert() { # name ca bits digest usage
  openssl req -newkey rsa:$3 -nodes -keyout $1.key -out $1.csr -subj "/CN=$1" 2>/dev/null
  printf "basicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=$5\n" > $1.ext
  openssl x509 -req -in $1.csr -CA $2.crt -CAkey $2.key -CAcreateserial -days 20 -$4 -extfile $1.ext -out $1.crt 2>/dev/null; }
ca ca; ca other
cert server ca 2048 sha256 serverAuth
cert client ca 2048 sha256 clientAuth
cert short ca 1024 sha256 serverAuth
cert sha1 ca 2048 sha1 serverAuth
openssl ecparam -name prime256v1 -genkey -noout -out ec.key
openssl req -new -key ec.key -out ec.csr -subj /CN=ec
openssl x509 -req -in ec.csr -CA ca.crt -CAkey ca.key -days 20 -sha256 -extfile server.ext -out ec.crt 2>/dev/null
openvpn --genkey secret ta.key
openvpn --genkey tls-crypt-v2-server v2s.key
openvpn --tls-crypt-v2 v2s.key --genkey tls-crypt-v2-client v2c.key
printf '#!/bin/sh\n[ "$(sed -n 1p $1)" = anna ] && [ "$(sed -n 2p $1)" = "se cret" ]\n' > auth.sh; chmod 755 auth.sh
chmod a+r *
"""

CERT = ["cert"]
LOGIN = "verify-client-cert none\nusername-as-common-name\nscript-security 2\nauth-user-pass-verify /work/auth.sh via-file\n"
# name: proto, server lines, client lines, options
CASES = {
    "udp-gcm-tlscrypt": ("udp", "tls-crypt ta.key", "", dict(key="tls-crypt")),
    "udp-chacha":       ("udp", "data-ciphers CHACHA20-POLY1305", "data-ciphers CHACHA20-POLY1305\n", {}),
    "udp-tlscryptv2":   ("udp", "tls-crypt-v2 v2s.key", "", dict(key="tls-crypt-v2")),
    "udp-tlsauth":      ("udp", "tls-auth ta.key 0", "key-direction 1\n", dict(key="tls-auth")),
    "udp-ec":           ("udp", "", "", dict(server="ec")),
    "udp-over-ipv6":    ("udp6", "", "", {}),
    "udp-tls12":        ("udp", "tls-version-max 1.2", "", {}),
    "tcp":              ("tcp-server", "", "", {}),
    "tcp-over-ipv6":    ("tcp6-server", "", "", {}),
    "login":            ("udp", LOGIN, "", dict(login=("anna", "se cret"))),
    "login-tcp":        ("tcp-server", LOGIN, "", dict(login=("anna", "se cret"))),
    "login-wrong":      ("udp", LOGIN, "", dict(login=("anna", "nope"), fails="AUTH_FAILED")),
    "cbc-only":         ("udp", "data-ciphers AES-256-CBC\ndata-ciphers-fallback AES-256-CBC\nauth SHA256", "cipher AES-256-CBC\nauth SHA256\n", {}),
    "cbc-no-ncp":       ("udp", "disable-dco\ndata-ciphers AES-128-CBC\ndata-ciphers-fallback AES-128-CBC", "cipher AES-128-CBC\n", {}),
    "blowfish":         ("udp", "providers legacy default\ndata-ciphers BF-CBC\ndata-ciphers-fallback BF-CBC", "cipher BF-CBC\n", dict(fails="")),
    "compress-stub":    ("udp", "compress stub-v2\npush \"compress stub-v2\"", "compress stub-v2\n", {}),
    "comp-lzo-no":      ("udp", "comp-lzo no\npush \"comp-lzo no\"", "compress lzo\n", {}),
    "comp-lzo":         ("udp", "disable-dco\nallow-compression yes\ncomp-lzo yes\npush \"comp-lzo yes\"", "compress lzo\n", {}),
    "lz4":              ("udp", "disable-dco\nallow-compression yes\ncompress lz4-v2\npush \"compress lz4-v2\"", "", {}),
    "short-key":        ("udp", "tls-cert-profile insecure", "", dict(server="short", fails="")),
    "sha1":             ("udp", "tls-cert-profile insecure", "", dict(server="sha1", fails="")),
    "short-key-allowed": ("udp", "tls-cert-profile insecure", "tls-cert-profile legacy\n", dict(server="short")),
    "wrong-ca":         ("udp", "", "", dict(ca="other", fails="")),
    "no-server":        (None, "", "", dict(silent=True)),
    "overrides":        ("udp", "push \"tun-mtu 1400\"\npush \"dns server 1 address 10.9.9.9\"", 'pull-filter ignore "dhcp-option DNS"\npull-filter ignore "dns server"\ndhcp-option DNS 9.9.9.9\npull-filter ignore "tun-mtu"\ntun-mtu 1280\n',
                         dict(expect=['"dns":["9.9.9.9"]', '"mtu":1280'])),
    "v4-only":          ("udp", "", "route-ipv6 ::/0\nredirect-gateway ipv6 def1 bypass-dhcp\n", dict(v4only=True, expect=['"defaultRoute4":true', '"defaultRoute6":false'])),
    "pushed":           ("udp", 'push "dhcp-option DOMAIN corp.example"\npush "dhcp-option DNS6 fd00::53"\npush "route 192.0.2.0 255.255.255.0 net_gateway"\npush "dhcp-option PROXY_HTTP proxy.example 8080"', "",
                         dict(expect=['"searchDomains":["corp.example"]', '"dns":["10.0.0.53","fd00::53"]', '"excludedRoutes":[{"address":"192.0.2.0"', '"httpProxy":{"host":"proxy.example","port":8080}'])),
    "restart":          ("udp", "", "", dict(restart="kill")),
    "restart-tcp":      ("tcp-server", "", "", dict(restart="kill")),
    "roam":             ("udp", "", "", dict(restart="signal")),
    "restart-login":    ("udp", LOGIN, "", dict(login=("anna", "se cret"), restart="kill")),
    "restart-token":    ("udp", LOGIN + "auth-gen-token 3600 300\n", "", dict(login=("anna", "se cret"), restart="kill")),
    "roam-token":       ("udp", LOGIN + "auth-gen-token 3600 300\n", "", dict(login=("anna", "se cret"), restart="signal")),
    "pause":            ("udp", "", "", dict(restart="pause")),
}

class Case:
    def __init__(self, name, number, work, binary):
        self.name, self.n, self.work, self.binary = name, number, work, binary
        self.proto, self.server, self.client, self.o = CASES[name]
        self.box = f"{SERVER}-{name}"

    def files(self):
        n, o = self.n, self.o
        if self.proto:
            v6 = "" if o.get("v4only") else f"server-ipv6 fd00:90:{n}::/64\n"
            with open(f"{self.work}/{self.name}.server", "w") as f:
                f.write(f"dev tun{n}\nproto {self.proto}\nport {20000 + n}\nserver 10.90.{n}.0 255.255.255.0\n{v6}"
                        f"topology subnet\nca ca.crt\ncert {o.get('server', 'server')}.crt\nkey {o.get('server', 'server')}.key\ndh none\n"
                        f"keepalive 2 8\nverb 4\npush \"dhcp-option DNS 10.0.0.53\"\n{self.server}\n")
        read = lambda p: open(f"{self.work}/{p}").read()
        v6 = self.proto and "6" in self.proto
        proto = "tcp" if self.proto and "tcp" in self.proto else "udp"
        text = (f"client\ndev tun\nproto {proto}{'6' if v6 else ''}\nremote {S6 if v6 else S4} {20000 + n}\nnobind\n"
                f"remote-cert-tls server\n{self.client}<ca>\n{read(o.get('ca', 'ca') + '.crt')}</ca>\n")
        if "login" in o:
            text += "auth-user-pass\n"
        else:
            text += f"<cert>\n{read('client.crt')}</cert>\n<key>\n{read('client.key')}</key>\n"
        if "key" in o:
            text += f"<{o['key']}>\n{read('v2c.key' if o['key'] == 'tls-crypt-v2' else 'ta.key')}</{o['key']}>\n"
        with open(f"{self.work}/{self.name}.ovpn", "w") as f:
            f.write(text)

    def serve(self):
        sh("docker", "exec", "-d", "-w", "/work", SERVER, "sh", "-c",
           f"exec openvpn --config {self.name}.server --writepid {self.name}.pid >> {self.name}.serverlog 2>&1")

    def log(self):
        try:
            return open(f"{self.work}/{self.name}.log", errors="replace").read()
        except FileNotFoundError:
            return ""

    def wait(self, text, seconds, count=1):
        end = time.time() + seconds
        while time.time() < end:
            if self.log().count(text) >= count:
                return True
            time.sleep(0.2)
        return False

    def need(self, ok, what):
        if not ok:
            raise AssertionError(what)

    def ping(self):
        targets = [f"10.90.{self.n}.1"] + ([] if self.o.get("v4only") else [f"fd00:90:{self.n}::1"])
        for t in targets:
            out = sh("docker", "exec", self.box, "ping", "-c", "3", "-i", "0.2", "-W", "3", t, check=False)
            self.need(" 0% packet loss" in out, f"ping {t}: {out[-200:]}")
            # In fragments; the first one may only teach the kernel their size.
            out = sh("docker", "exec", self.box, "ping", "-c", "3", "-i", "0.2", "-W", "3", "-s", "3000", "-p", "00", t, check=False)
            self.need(re.search("[23] received", out), f"large ping {t}: {out[-200:]}")

    def speed(self):
        out = []
        for direction in ([], ["-R"]):
            port = str(21000 + self.n)
            sh("docker", "exec", "-d", SERVER, "iperf3", "-s", "-1", "-p", port)
            time.sleep(0.5)
            r = sh("docker", "exec", self.box, "iperf3", "-c", f"10.90.{self.n}.1", "-p", port, "-t", "2", "-f", "m", *direction, check=False)
            m = re.search(r"([\d.]+) Mbits/sec.*receiver", r)
            self.need(m and float(m[1]) > 1, "no throughput: " + r[-300:])
            out.append(m[1])
        return "/".join(out) + " Mbit/s"

    def signal(self, sig):
        sh("docker", "exec", self.box, "pkill", sig, "-x", "client")

    def fds(self):
        return int(sh("docker", "exec", self.box, "sh", "-c", "ls /proc/$(pgrep -x client)/fd | wc -l"))

    def run(self):
        o = self.o
        if self.proto:
            self.serve()
        user, password = o.get("login", ("-", "-"))
        sh("docker", "run", "-d", "--name", self.box, "--network", NET, "--cap-add", "NET_ADMIN", "--device", "/dev/net/tun",
           "--sysctl", "net.ipv6.conf.all.disable_ipv6=0", "--security-opt", "seccomp=unconfined",
           "-v", f"{self.work}:/work", "-v", f"{HERE}:/tests:ro", "-v", f"{self.binary}:/client:ro", IMAGE,
           "sh", "-c", 'exec setarch -R /client "$@" > /work/$0.log 2>&1', self.name, f"/work/{self.name}.ovpn", user, password, "/tests/configure.py")
        note = ""
        if o.get("silent"):
            time.sleep(6)
            self.need("EVENT CONNECTED" not in self.log(), "connected to nothing")
        elif "fails" in o:
            self.wait("FINISHED", 20)
            log = self.log()
            self.need("EVENT CONNECTED" not in log, "connected, but must not")
            self.need(o["fails"] in log, f"no {o['fails']}")
            note = " | ".join(re.findall(r"EVENT (\S+ error.*)", log)[:3]) or "no error event"
            if "FINISHED" in log:
                return note
        else:
            self.need(self.wait("EVENT CONNECTED", 20), "not connected")
            for text in o.get("expect", []):
                self.need(text in self.log(), f"missing {text}")
            self.ping()
            if "restart" in o:
                before = self.fds()
                rounds = 1 if o["restart"] == "kill" else 8 if o["restart"] == "signal" else 2
                for i in range(rounds):
                    if o["restart"] == "kill":
                        sh("docker", "exec", SERVER, "sh", "-c", f"kill -9 $(cat /work/{self.name}.pid)")
                        time.sleep(2)
                        self.serve()
                    self.signal({"signal": "-USR1", "pause": "-USR2"}.get(o["restart"], "-CONT"))
                    self.need(self.wait("EVENT CONNECTED", 40, i + 2), f"not connected again ({i})")
                    self.ping()
                self.need(self.fds() <= before, f"descriptors {before} -> {self.fds()}")
                note = f"interface configured {self.log().count('CONFIGURE')}x in {rounds + 1} connects, "
            note += self.speed()
        start = time.time()
        self.signal("-TERM")
        self.need(self.wait("FREED", 10), "did not end")
        self.need(time.time() - start < 4, "ended slowly")
        self.need("FINISHED []" in self.log(), "error after a normal end")
        return note

    def __call__(self):
        try:
            result = "ok    " + self.run()
        except AssertionError as e:
            result = f"FAIL  {e}"
        if re.search(r"ERROR: \w+Sanitizer|WARNING: ThreadSanitizer|runtime error:", self.log()):
            result = "FAIL  sanitizer report; " + result
        return self.name, result

def main():
    binary = os.path.abspath(sys.argv[1])
    names = sys.argv[2:] or list(CASES)
    work = os.environ.get("PVOVPN_WORK") or tempfile.mkdtemp(prefix="pvovpn-")
    os.chmod(work, 0o755)
    clean = lambda: sh("docker", "rm", "-f", SERVER, *(f"{SERVER}-{n}" for n in CASES), check=False)
    clean()
    sh("docker", "network", "rm", NET, check=False)
    sh("docker", "network", "create", "--ipv6", "--subnet", "172.31.77.0/24", "--subnet", "fd00:77::/64", NET)
    try:
        sh("docker", "run", "--rm", "--user", str(os.getuid()), "-v", f"{work}:/work", IMAGE, "sh", "-c", PKI)
        sh("docker", "run", "-d", "--name", SERVER, "--network", NET, "--ip", S4, "--ip6", S6, "--cap-add", "NET_ADMIN",
           "--device", "/dev/net/tun", "--sysctl", "net.ipv6.conf.all.disable_ipv6=0", "-v", f"{work}:/work", IMAGE, "sleep", "600")
        cases = [Case(n, list(CASES).index(n) + 1, work, binary) for n in names]
        for c in cases:
            c.files()
        bad = 0
        with concurrent.futures.ThreadPoolExecutor(8) as pool:
            for name, result in pool.map(lambda c: c(), cases):
                print(f"{name:18} {result}", flush=True)
                bad += result.startswith("FAIL")
        print(f"{len(cases) - bad} of {len(cases)} passed, logs in {work}")
        return bad > 0
    finally:
        clean()
        sh("docker", "network", "rm", NET, check=False)

if __name__ == "__main__":
    sys.exit(main())
