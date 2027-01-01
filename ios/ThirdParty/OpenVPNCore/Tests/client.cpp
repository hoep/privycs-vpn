// Command-line client for run-tests.sh: connects the wrapper to a tun device.
//   client PROFILE USER|- PASSWORD|- CONFIGURE-COMMAND
// SIGUSR1 connects again, SIGUSR2 pauses for two seconds, SIGTERM ends.
#include <fcntl.h>
#include <linux/if.h>
#include <linux/if_tun.h>
#include <poll.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <unistd.h>

#include <atomic>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iterator>
#include <string>

#include "privycs_openvpn.h"

static int tun = -1;
static std::string command;
static std::atomic<bool> finished{false};
static volatile sig_atomic_t again = 0, nap = 0, quit = 0;

int main(int argc, char **argv)
{
    if (argc != 5)
        return 2;
    setvbuf(stdout, nullptr, _IOLBF, 0);
    std::ifstream file(argv[1]);
    const std::string profile((std::istreambuf_iterator<char>(file)), {});
    command = argv[4];

    tun = open("/dev/net/tun", O_RDWR | O_NONBLOCK);
    ifreq request{};
    request.ifr_flags = IFF_TUN | IFF_NO_PI;
    std::strcpy(request.ifr_name, "tun0");
    if (ioctl(tun, TUNSETIFF, &request) != 0)
        return perror("tun"), 2;
    signal(SIGUSR1, [](int) { again = 1; });
    signal(SIGUSR2, [](int) { nap = 1; });
    signal(SIGTERM, [](int) { quit = 1; });

    pvovpn_callbacks callbacks{};
    callbacks.event = [](void *, const char *name, const char *info, bool error, bool fatal)
    { printf("EVENT %s%s%s [%s]\n", name, error ? " error" : "", fatal ? " fatal" : "", info); };
    callbacks.log = [](void *, const char *text)
    { printf("LOG %s", text); };
    callbacks.configure = [](void *, const char *json)
    {
        printf("CONFIGURE %s\n", json);
        const pid_t pid = fork();
        if (pid == 0)
        {
            execl(command.c_str(), command.c_str(), json, nullptr);
            _exit(127);
        }
        int status = 1;
        waitpid(pid, &status, 0);
        return status == 0;
    };
    callbacks.packets = [](void *, const pvovpn_packet *p, size_t n)
    {
        for (size_t i = 0; i < n; ++i)
            if (write(tun, p[i].data, p[i].size) < 0)
                printf("TUN write: %s\n", std::strerror(errno));
    };
    callbacks.finished = [](void *, const char *error)
    {
        printf("FINISHED [%s]\n", error);
        finished = true;
    };

    printf("VERSION %s\n", pvovpn_version());
    pvovpn *client = pvovpn_new(callbacks);
    pvovpn_config config{};
    config.profile = profile.c_str();
    config.username = std::strcmp(argv[2], "-") ? argv[2] : nullptr;
    config.password = argv[3];
    config.no_client_cert = profile.find("<cert>") == std::string::npos;
    config.app_version = "test 1";
    if (char *error = pvovpn_start(client, &config))
    {
        printf("REFUSED [%s]\n", error);
        pvovpn_free_string(error);
        pvovpn_free(client);
        return 1;
    }

    char packet[65536];
    pollfd wait{tun, POLLIN, 0};
    while (!finished && !quit)
    {
        if (again)
            again = 0, pvovpn_reconnect(client);
        if (nap)
        {
            nap = 0;
            pvovpn_pause(client);
            sleep(2);
            pvovpn_resume(client);
        }
        if (poll(&wait, 1, 100) <= 0)
            continue;
        for (ssize_t n; (n = read(tun, packet, sizeof packet)) > 0;)
            pvovpn_send(client, packet, static_cast<size_t>(n));
    }
    int64_t in = 0, out = 0;
    pvovpn_stats(client, &in, &out);
    printf("STATS in=%lld out=%lld\n", static_cast<long long>(in), static_cast<long long>(out));
    pvovpn_free(client);
    printf("FREED\n");
}
