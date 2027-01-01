// Connects to a server on this machine and pings it through the tunnel without
// a tunnel interface of its own. Meant for macOS, where the sockets behind the
// wrapper behave differently than on Linux; see loopback.sh.
#include <dirent.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <functional>
#include <iterator>
#include <string>
#include <vector>

#include "privycs_openvpn.h"

static std::atomic<int> connects{0}, configured{0}, replies{0};
static std::atomic<bool> finished{false};

static uint16_t checksum(const uint8_t *p, size_t n)
{
    uint32_t sum = 0;
    for (size_t i = 0; i < n; i += 2)
        sum += static_cast<uint32_t>(p[i] << 8 | (i + 1 < n ? p[i + 1] : 0));
    while (sum >> 16)
        sum = (sum & 0xFFFF) + (sum >> 16);
    return static_cast<uint16_t>(~sum);
}

static std::vector<uint8_t> ping(size_t size, uint16_t number)
{
    std::vector<uint8_t> p(size);
    const uint8_t head[] = {0x45, 0, uint8_t(size >> 8), uint8_t(size), 0, 0, 0, 0, 64, 1, 0, 0, 10, 90, 1, 2, 10, 90, 1, 1};
    std::memcpy(p.data(), head, sizeof head);
    const auto put = [&](size_t at, uint16_t v) { p[at] = uint8_t(v >> 8); p[at + 1] = uint8_t(v); };
    put(10, checksum(p.data(), 20));
    p[20] = 8;
    put(26, number);
    put(22, checksum(p.data() + 20, size - 20));
    return p;
}

static bool wait(const std::function<bool()> &done, int seconds)
{
    for (int i = 0; i < seconds * 50; ++i)
    {
        if (done())
            return true;
        usleep(20000);
    }
    return done();
}

static int descriptors()
{
    int n = 0;
    DIR *dir = opendir("/dev/fd");
    while (readdir(dir))
        ++n;
    closedir(dir);
    return n;
}

#define CHECK(condition) \
    if (!(condition))    \
        return printf("FAIL line %d: %s (connects %d, configured %d, replies %d)\n", __LINE__, #condition, connects.load(), configured.load(), replies.load()), 1

int main(int, char **argv)
{
    setvbuf(stdout, nullptr, _IOLBF, 0);
    std::ifstream file(argv[1]);
    const std::string profile((std::istreambuf_iterator<char>(file)), {});
    const int before = descriptors();

    pvovpn_callbacks callbacks{};
    callbacks.event = [](void *, const char *name, const char *info, bool, bool)
    {
        printf("EVENT %s [%s]\n", name, info);
        connects += !std::strcmp(name, "CONNECTED");
    };
    callbacks.log = [](void *, const char *) {};
    callbacks.configure = [](void *, const char *json) { printf("CONFIGURE %s\n", json); ++configured; return true; };
    callbacks.packets = [](void *, const pvovpn_packet *p, size_t n)
    {
        for (size_t i = 0; i < n; ++i)
            replies += p[i].size > 20 && p[i].data[0] == 0x45 && p[i].data[9] == 1 && p[i].data[20] == 0;
    };
    callbacks.finished = [](void *, const char *error) { printf("FINISHED [%s]\n", error); finished = true; };

    printf("%s\n", pvovpn_version());
    pvovpn *client = pvovpn_new(callbacks);
    pvovpn_config config{};
    config.profile = profile.c_str();
    if (char *error = pvovpn_start(client, &config))
        return printf("FAIL %s\n", error), 1;

    for (int round = 1; round <= 5; ++round)
    {
        CHECK(wait([&] { return connects == round; }, 20));
        // Single packets, then a burst as large as an upload makes it.
        replies = 0;
        CHECK(wait([&] { const auto p = ping(84, 1); pvovpn_send(client, p.data(), p.size()); return replies > 0; }, 10));
        usleep(300000);
        replies = 0;
        for (uint16_t i = 0; i < 1000; ++i)
        {
            const auto p = ping(1400, i);
            pvovpn_send(client, p.data(), p.size());
            if (i % 50 == 49)
                usleep(5000); // what a real connection's congestion control does
        }
        CHECK(wait([&] { return replies >= 900; }, 5));
        printf("round %d: %d of 1000 replies, %d descriptors\n", round, replies.load(), descriptors());
        if (round == 3)
        {
            pvovpn_pause(client);
            sleep(1);
            pvovpn_resume(client);
        }
        else if (round < 5)
            pvovpn_reconnect(client);
    }
    CHECK(configured == 1);
    int64_t in = 0, out = 0;
    pvovpn_stats(client, &in, &out);
    CHECK(in > 5 * 900 * 1400 && out > 5 * 900 * 1400);
    pvovpn_free(client);
    CHECK(finished);
    CHECK(descriptors() <= before + 1);
    printf("ok\n");
}
