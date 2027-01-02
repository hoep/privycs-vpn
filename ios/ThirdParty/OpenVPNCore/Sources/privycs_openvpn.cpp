// Replaces openvpn/netconf/hwaddr.hpp: with `push-peer-info` in a profile, the
// core would send the server the MAC address of a Mac or the vendor id of an
// iPhone. The server only needs to know the version.
#define OPENVPN_NETCONF_HWADDR_H
#include <openvpn/addr/ip.hpp>
namespace openvpn {
inline std::string get_hwaddr(IP::Addr)
{
    return std::string();
}
} // namespace openvpn

// The OpenVPN 3 core expects to be compiled as part of the program that uses
// it, so this file includes it.
#include <client/ovpncli.cpp>

#include <poll.h>
#include <pthread.h>
#include <sys/socket.h>
#include <sys/uio.h>

#include <atomic>
#include <cstring>
#include <memory>
#include <mutex>
#include <thread>

#include "privycs_openvpn.h"

using namespace openvpn;

namespace {

// Apple's tun interfaces put the protocol family in front of every packet, and
// the core expects the same from ours.
#if defined(__APPLE__)
constexpr size_t kPrefix = 4;
#else
constexpr size_t kPrefix = 0;
#endif

constexpr size_t kMaxPacket = 9216;
constexpr size_t kBatch = 32;

std::string quoted(const std::string &s)
{
    std::string out = "\"";
    for (const unsigned char c : s)
    {
        if (c == '"' || c == '\\')
            (out += '\\') += static_cast<char>(c);
        else if (c < 0x20)
        {
            char buf[8];
            std::snprintf(buf, sizeof buf, "\\u%04x", c);
            out += buf;
        }
        else
            out += static_cast<char>(c);
    }
    return out + "\"";
}

std::string joined(const std::vector<std::string> &items)
{
    std::string out = "[";
    for (const auto &i : items)
        (out += out.size() > 1 ? "," : "") += i;
    return out + "]";
}

/// The tunnel interface as the core sees it: one end of a socket pair. What the
/// core writes there goes to the app, what the app sends comes out of it.
class Pipe
{
  public:
    Pipe(const pvovpn_callbacks &callbacks)
        : cb_(callbacks)
    {
        int s[2], w[2];
        if (::socketpair(AF_UNIX, SOCK_DGRAM, 0, s) != 0)
            throw Exception("tunnel socket: " + std::string(std::strerror(errno)));
        app_.reset(s[0]);
        core_.reset(s[1]);
        if (::pipe(w) != 0)
            throw Exception("tunnel pipe: " + std::string(std::strerror(errno)));
        wake_read_.reset(w[0]);
        wake_write_.reset(w[1]);
        for (const int fd : s)
        {
            // The system may allow less than we would like.
            for (const int option : {SO_SNDBUF, SO_RCVBUF})
                for (int size = 512 * 1024; size >= 64 * 1024; size /= 2)
                    if (::setsockopt(fd, SOL_SOCKET, option, &size, sizeof size) == 0)
                        break;
            ::fcntl(fd, F_SETFL, ::fcntl(fd, F_GETFL) | O_NONBLOCK);
            ::fcntl(fd, F_SETFD, FD_CLOEXEC);
        }
        reader_ = std::thread([this]
                              { read(); });
    }

    ~Pipe()
    {
        wake_write_.close();
        reader_.join();
    }

    /// The core closes this end itself, except on iOS and tvOS.
    int core_end()
    {
#if defined(OPENVPN_PLATFORM_IPHONE)
        return core_();
#else
        return core_.release();
#endif
    }

    void send(const void *packet, size_t size)
    {
        if (size == 0 || size > kMaxPacket)
            return;
        const int version = *static_cast<const uint8_t *>(packet) >> 4;
        uint32_t family = htonl(version == 6 ? AF_INET6 : AF_INET);
        iovec part[2] = {{&family, kPrefix}, {const_cast<void *>(packet), size}};
        msghdr msg{};
        msg.msg_iov = kPrefix ? part : part + 1;
        msg.msg_iovlen = kPrefix ? 2 : 1;
        // A burst can outrun the core; a short wait costs less than a lost packet.
        for (int attempt = 0; attempt < 10; ++attempt)
        {
            if (::sendmsg(app_(), &msg, 0) >= 0)
                return;
            if (errno != ENOBUFS && errno != EAGAIN && errno != EINTR)
                return;
            ::usleep(100);
        }
    }

  private:
    void read()
    {
        std::vector<uint8_t> buffer(kBatch * 2048 + kMaxPacket + kPrefix);
        pvovpn_packet packets[kBatch];
        pollfd wait[2] = {{app_(), POLLIN, 0}, {wake_read_(), POLLIN, 0}};
        for (;;)
        {
            if (::poll(wait, 2, -1) < 0)
            {
                if (errno == EINTR)
                    continue;
                return;
            }
            if (wait[1].revents)
                return;

            size_t count = 0, used = 0;
            ssize_t got = 0;
            while (count < kBatch && buffer.size() - used >= kMaxPacket + kPrefix)
            {
                got = ::recv(app_(), buffer.data() + used, kMaxPacket + kPrefix, 0);
                if (got <= 0)
                    break;
                if (static_cast<size_t>(got) > kPrefix)
                    packets[count++] = {buffer.data() + used + kPrefix, static_cast<size_t>(got) - kPrefix};
                used += static_cast<size_t>(got);
            }
            const int error = errno;
            if (count)
                cb_.packets(cb_.context, packets, count);
            // The core has closed its end.
            if (got == 0 || (got < 0 && error != EAGAIN && error != EWOULDBLOCK && error != EINTR))
                return;
        }
    }

    const pvovpn_callbacks &cb_;
    ScopedFD app_, core_, wake_read_, wake_write_;
    std::thread reader_;
};

/// What the server wants the tunnel interface to look like.
struct Network
{
    std::string remote;
    std::vector<std::string> addresses, routes, excluded;
    std::vector<std::string> dns, search, split, bypass;
    std::string pac, http, https;
    int mtu = 0;
    bool gateway4 = false, gateway6 = false, block4 = false, block6 = false;

    std::string json() const
    {
        const auto flag = [](bool b)
        { return b ? "true" : "false"; };
        std::ostringstream out;
        out << "{\"remote\":" << quoted(remote)
            << ",\"addresses\":" << joined(addresses)
            << ",\"routes\":" << joined(routes)
            << ",\"excludedRoutes\":" << joined(excluded)
            << ",\"defaultRoute4\":" << flag(gateway4)
            << ",\"defaultRoute6\":" << flag(gateway6)
            << ",\"block4\":" << flag(block4)
            << ",\"block6\":" << flag(block6)
            << ",\"dns\":" << joined(dns)
            << ",\"searchDomains\":" << joined(search)
            << ",\"splitDomains\":" << joined(split)
            << ",\"mtu\":" << mtu
            << ",\"proxyBypass\":" << joined(bypass);
        if (!pac.empty())
            out << ",\"proxyConfigURL\":" << quoted(pac);
        if (!http.empty())
            out << ",\"httpProxy\":" << http;
        if (!https.empty())
            out << ",\"httpsProxy\":" << https;
        out << "}";
        return out.str();
    }

    static std::string address(const std::string &ip, int prefix, bool v6, const std::string &gateway = "")
    {
        return "{\"address\":" + quoted(ip) + ",\"prefix\":" + std::to_string(prefix)
               + ",\"ipv6\":" + (v6 ? "true" : "false") + ",\"gateway\":" + quoted(gateway) + "}";
    }

    static std::string proxy(const std::string &host, int port)
    {
        return "{\"host\":" + quoted(host) + ",\"port\":" + std::to_string(port) + "}";
    }
};

class Client : public ClientAPI::OpenVPNClient
{
  public:
    Client(const pvovpn_callbacks &callbacks)
        : cb_(callbacks)
    {
    }

    int (*open_interface)(void *, const char *) = nullptr;
    bool (*protect)(void *, int, const char *) = nullptr;

    bool socket_protect(openvpn_io::detail::socket_type socket, std::string remote, bool) override
    {
        return !protect || protect(cb_.context, socket, remote.c_str());
    }

    void send(const void *packet, size_t size)
    {
        // Keeps the pipe alive during the call, should the core drop it now.
        std::shared_ptr<Pipe> pipe;
        {
            const std::lock_guard<std::mutex> lock(mutex_);
            pipe = pipe_;
        }
        if (pipe)
            pipe->send(packet, size);
    }

    // MARK: Interface

    bool tun_builder_new() override
    {
        net_ = Network();
        return true;
    }
    bool tun_builder_set_layer(int layer) override
    {
        return layer == 3;
    }
    bool tun_builder_set_remote_address(const std::string &address, bool) override
    {
        net_.remote = address;
        return true;
    }
    bool tun_builder_add_address(const std::string &address, int prefix, const std::string &gateway, bool ipv6, bool) override
    {
        net_.addresses.push_back(Network::address(address, prefix, ipv6, gateway));
        return true;
    }
    bool tun_builder_reroute_gw(bool ipv4, bool ipv6, unsigned int) override
    {
        net_.gateway4 = ipv4;
        net_.gateway6 = ipv6;
        return true;
    }
    bool tun_builder_add_route(const std::string &address, int prefix, int, bool ipv6) override
    {
        net_.routes.push_back(Network::address(address, prefix, ipv6));
        return true;
    }
    bool tun_builder_exclude_route(const std::string &address, int prefix, int, bool ipv6) override
    {
        net_.excluded.push_back(Network::address(address, prefix, ipv6));
        return true;
    }
    bool tun_builder_set_dns_options(const DnsOptions &dns) override
    {
        // One resolver only, and on port 53: the systems know no more. The
        // core has sorted the servers by priority.
        for (const auto &[priority, server] : dns.servers)
        {
            if (server.transport == DnsServer::Transport::HTTPS || server.transport == DnsServer::Transport::TLS)
                continue;
            for (const auto &a : server.addresses)
                net_.dns.push_back(quoted(a.address));
            for (const auto &d : server.domains)
                net_.split.push_back(quoted(d.domain));
            break;
        }
        for (const auto &d : dns.search_domains)
            net_.search.push_back(quoted(d.domain));
        return true;
    }
    bool tun_builder_set_mtu(int mtu) override
    {
        net_.mtu = mtu;
        return true;
    }
    bool tun_builder_set_session_name(const std::string &) override
    {
        return true;
    }
    bool tun_builder_add_proxy_bypass(const std::string &host) override
    {
        net_.bypass.push_back(quoted(host));
        return true;
    }
    bool tun_builder_set_proxy_auto_config_url(const std::string &url) override
    {
        net_.pac = url;
        return true;
    }
    bool tun_builder_set_proxy_http(const std::string &host, int port) override
    {
        net_.http = Network::proxy(host, port);
        return true;
    }
    bool tun_builder_set_proxy_https(const std::string &host, int port) override
    {
        net_.https = Network::proxy(host, port);
        return true;
    }
    bool tun_builder_add_wins_server(const std::string &) override
    {
        return true;
    }
    bool tun_builder_set_allow_family(int family, bool allow) override
    {
        (family == AF_INET6 ? net_.block6 : net_.block4) = !allow;
        return true;
    }
    int tun_builder_establish() override
    {
        if (open_interface)
            return open_interface(cb_.context, net_.json().c_str());
        if (!cb_.configure(cb_.context, net_.json().c_str()))
            return -1;
        auto pipe = std::make_shared<Pipe>(cb_);
        const int fd = pipe->core_end();
        replace(std::move(pipe));
        return fd;
    }
    void tun_builder_teardown(bool) override
    {
        replace(nullptr);
    }

    // MARK: Events

    bool pause_on_connection_timeout() override
    {
        return false;
    }
    void event(const ClientAPI::Event &e) override
    {
        cb_.event(cb_.context, e.name.c_str(), e.info.c_str(), e.error, e.fatal);
    }
    void acc_event(const ClientAPI::AppCustomControlMessageEvent &) override
    {
    }
    void log(const ClientAPI::LogInfo &info) override
    {
        cb_.log(cb_.context, info.text.c_str());
    }
    void external_pki_cert_request(ClientAPI::ExternalPKICertRequest &request) override
    {
        request.error = true;
        request.errorText = "the profile contains no client certificate";
    }
    void external_pki_sign_request(ClientAPI::ExternalPKISignRequest &request) override
    {
        request.error = true;
        request.errorText = "the profile contains no client certificate";
    }

  private:
    void replace(std::shared_ptr<Pipe> pipe)
    {
        const std::lock_guard<std::mutex> lock(mutex_);
        pipe_.swap(pipe);
    }

    const pvovpn_callbacks &cb_;
    Network net_;
    std::mutex mutex_;
    std::shared_ptr<Pipe> pipe_;
};

char *copied(const std::string &s)
{
    return ::strdup(s.c_str());
}

} // namespace

struct pvovpn
{
    const pvovpn_callbacks callbacks;
    Client client{callbacks};
    pthread_t thread{};
    bool started = false;
    std::atomic<bool> stopping{false};
    std::atomic<bool> ended{false};

    void run()
    {
        ClientAPI::Status status;
        if (!stopping)
            status = client.connect();
        std::string error;
        if (status.error && !stopping)
            error = status.status.empty() ? status.message : status.status + ": " + status.message;
        callbacks.finished(callbacks.context, error.c_str());
        ended = true;
    }
};

pvovpn *pvovpn_new(pvovpn_callbacks callbacks)
{
    return new pvovpn{callbacks};
}

void pvovpn_use_interface(pvovpn *c, int (*open)(void *, const char *), bool (*protect)(void *, int, const char *))
{
    c->client.open_interface = open;
    c->client.protect = protect;
}

char *pvovpn_start(pvovpn *c, const pvovpn_config *config)
{
    if (c->started)
        return copied("already started");
    ClientAPI::Config cfg;
    cfg.content = config->profile;
    cfg.guiVersion = config->app_version ? config->app_version : "";
    cfg.disableClientCert = config->no_client_cert;
    // Keep the interface while reconnecting, so that nothing goes around it.
    cfg.tunPersist = true;
    // `dhcp-option DOMAIN` is a search domain; only `dns server … resolve-domains`
    // limits what the server is asked.
    cfg.dhcpSearchDomainsAsSplitDomains = false;
    // Servers before 2.4 offer AES-CBC only. This does not bring back the
    // broken 64-bit ciphers (Blowfish, 3DES).
    cfg.enableNonPreferredDCAlgorithms = true;
    // Never compress what we send. Without this the core refuses servers that
    // merely mention compression, even `comp-lzo no`.
    cfg.compressionMode = "asym";
    // 2048 bits and SHA-256 at least, unless the profile says otherwise.
    cfg.tlsCertProfileOverride = "preferred-default";

    const ClientAPI::EvalConfig eval = c->client.eval_config(cfg);
    if (eval.error)
        return copied(eval.message);
    if (config->username)
    {
        ClientAPI::ProvideCreds creds;
        creds.username = config->username;
        creds.password = config->password ? config->password : "";
        const ClientAPI::Status status = c->client.provide_creds(creds);
        if (status.error)
            return copied(status.message);
    }

    pthread_attr_t attr;
    ::pthread_attr_init(&attr);
    // Secondary threads get 512 KB on Apple systems, tight for TLS handshakes.
    ::pthread_attr_setstacksize(&attr, 1024 * 1024);
    const int error = ::pthread_create(&c->thread, &attr, [](void *p) -> void *
                                       { static_cast<pvovpn *>(p)->run(); return nullptr; },
                                       c);
    ::pthread_attr_destroy(&attr);
    if (error)
        return copied(std::string("thread: ") + std::strerror(error));
    c->started = true;
    return nullptr;
}

void pvovpn_free(pvovpn *c)
{
    if (c->started)
    {
        c->stopping = true;
        // The core ignores a stop that comes before its loop runs, so repeat it.
        while (!c->ended)
        {
            c->client.stop();
            ::usleep(20 * 1000);
        }
        ::pthread_join(c->thread, nullptr);
    }
    delete c;
}

void pvovpn_reconnect(pvovpn *c)
{
    c->client.reconnect(0);
}

void pvovpn_pause(pvovpn *c)
{
    c->client.pause("network unavailable");
}

void pvovpn_resume(pvovpn *c)
{
    c->client.resume();
}

void pvovpn_send(pvovpn *c, const void *packet, size_t size)
{
    c->client.send(packet, size);
}

void pvovpn_stats(pvovpn *c, int64_t *received, int64_t *sent)
{
    const ClientAPI::TransportStats s = c->client.transport_stats();
    *received = s.bytesIn;
    *sent = s.bytesOut;
}

void pvovpn_free_string(char *text)
{
    std::free(text);
}

const char *pvovpn_version(void)
{
    static const std::string version = std::string("OpenVPN ") + OPENVPN_VERSION + ", " + OpenSSL_version(OPENSSL_VERSION);
    return version.c_str();
}
