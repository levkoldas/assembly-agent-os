/* End-to-end TLS 1.3 handshake check of the guest client (runtime/tls via
 * system/web_tls) against OpenSSL's s_server on the host.
 *
 * The probe generates two private test PKIs in its workspace and runs one
 * s_server per PKI on a free loopback port:
 *   - ECDSA P-256 CA and leaf, key exchange restricted to secp256r1
 *     (exercises p256_keypair, p256_ecdh and p256_ecdsa_verify);
 *   - Ed25519 CA and leaf, key exchange restricted to X25519
 *     (exercises x25519_keypair/x25519_scalarmult and ed25519_verify).
 * Each server sends leaf + CA and uses -WWW from a separate directory that
 * contains only the test document. The guest reaches the IPv4 loopback
 * listener at 10.0.2.2 over QEMU user networking, imports the CA
 * certificate as its trust anchor and runs fetch-https, which must report the
 * HTTP status and the exact body length.  A fetch whose anchor is the other
 * PKI's CA must fail: the anchor really gates the handshake. */
#define _GNU_SOURCE
#include "qemu_probe.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define WHO "TLS handshake probe"
#define BODY "tls handshake probe body\n"

static char dir[] = "/tmp/tls-probe-XXXXXX";
static pid_t servers[2];

static void cleanup(void)
{
    for (int i = 0; i < 2; i++)
        if (servers[i] > 0) {
            kill(servers[i], SIGTERM);
            while (waitpid(servers[i], NULL, 0) < 0 && errno == EINTR) {}
            servers[i] = 0;
        }
    char cmd[128];
    snprintf(cmd, sizeof cmd, "rm -rf '%s'", dir);
    if (system(cmd) != 0) fprintf(stderr, WHO ": could not remove %s\n", dir);
}

static void run(const char *fmt, ...)
{
    char cmd[2048];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(cmd, sizeof cmd, fmt, ap);
    va_end(ap);
    if (system(cmd) != 0) qp_fail(WHO ": command failed: %s", cmd);
}

/* CA + leaf for SAN tls.test, valid from yesterday for two days.  alg is an
 * openssl genpkey algorithm spec. */
static void make_pki(const char *name, const char *alg)
{
    char nb[32], na[32];
    time_t now = time(NULL);
    time_t t0 = now - 86400, t1 = now + 2 * 86400;
    strftime(nb, sizeof nb, "%Y%m%d%H%M%SZ", gmtime(&t0));
    strftime(na, sizeof na, "%Y%m%d%H%M%SZ", gmtime(&t1));
    run("cd '%s' && openssl genpkey %s -out %s-ca.key 2>/dev/null && "
        "openssl genpkey %s -out %s-leaf.key 2>/dev/null && "
        "printf '[ca]\\nbasicConstraints=critical,CA:TRUE\\n[leaf]\\n"
        "basicConstraints=critical,CA:FALSE\\nsubjectAltName=DNS:tls.test\\n' > %s.ext && "
        "openssl req -new -key %s-ca.key -subj '/CN=TLS Probe %s CA' -out %s-ca.csr -config /dev/null && "
        "openssl x509 -req -in %s-ca.csr -key %s-ca.key -not_before %s -not_after %s "
        "-extfile %s.ext -extensions ca -out %s-ca.pem 2>/dev/null && "
        "openssl req -new -key %s-leaf.key -subj '/CN=tls.test' -out %s-leaf.csr -config /dev/null && "
        "openssl x509 -req -in %s-leaf.csr -CA %s-ca.pem -CAkey %s-ca.key -not_before %s "
        "-not_after %s -extfile %s.ext -extensions leaf -out %s-leaf.pem 2>/dev/null && "
        "openssl x509 -in %s-ca.pem -outform DER -out %s-ca.der",
        dir, alg, name, alg, name, name, name, name, name, name, name, nb, na, name, name,
        name, name, name, name, name, nb, na, name, name, name, name);
}

static int free_port(void)
{
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t len = sizeof a;
    if (fd < 0 || bind(fd, (struct sockaddr *)&a, sizeof a) || getsockname(fd, (struct sockaddr *)&a, &len))
        qp_fail(WHO ": cannot pick a port");
    close(fd);
    return ntohs(a.sin_port);
}

static void start_server(pid_t *server, const char *name, const char *groups,
                         int port, const char *serve_dir)
{
    pid_t pid = fork();
    if (pid < 0) qp_fail(WHO ": fork failed");
    if (pid == 0) {
        char addr[32], cert[128], key[128], chain[128];
        snprintf(addr, sizeof addr, "127.0.0.1:%d", port);
        snprintf(cert, sizeof cert, "%s/%s-leaf.pem", dir, name);
        snprintf(key, sizeof key, "%s/%s-leaf.key", dir, name);
        snprintf(chain, sizeof chain, "%s/%s-ca.pem", dir, name);
        if (chdir(serve_dir) != 0) _exit(127);
        int null = open("/dev/null", 1);
        if (null >= 0) dup2(null, 1);
        execlp("openssl", "openssl", "s_server", "-quiet", "-tls1_3", "-groups", groups,
               "-4", "-accept", addr, "-cert", cert, "-key", key, "-cert_chain", chain, "-WWW",
               (char *)NULL);
        _exit(127);
    }
    *server = pid;
    /* Ready once the port accepts. */
    double deadline = qp_now() + 10.0;
    while (qp_now() < deadline) {
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(port),
                                .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
        int ok = connect(fd, (struct sockaddr *)&a, sizeof a) == 0;
        close(fd);
        if (ok) return;
        qp_sleep(0.05);
    }
    qp_fail(WHO ": s_server %s did not listen on %d", name, port);
}

static char *hex_file(const char *name)
{
    char path[128];
    snprintf(path, sizeof path, "%s/%s", dir, name);
    FILE *f = fopen(path, "rb");
    if (!f) qp_fail(WHO ": cannot read %s", path);
    static char hex[2][8192];
    static int slot;
    char *h = hex[slot++ & 1];
    size_t n = 0;
    int c;
    while ((c = fgetc(f)) != EOF && n + 3 < sizeof hex[0]) n += (size_t)sprintf(h + n, "%02x", c);
    fclose(f);
    return h;
}

static void expect(struct qp_serial *s, const char *cmd, const char *want, double timeout)
{
    size_t len;
    const char *out = qp_command(s, cmd, timeout, &len);
    if (!qp_contains(out, len, want)) {
        qp_fail(WHO ": '%.80s' did not report '%s': %s", cmd, want, qp_tail(out, len, 1200));
    }
}

int main(void)
{
    if (!mkdtemp(dir)) qp_fail(WHO ": mkdtemp failed");
    if (atexit(cleanup) != 0) {
        cleanup();
        qp_fail(WHO ": cannot register cleanup");
    }
    char serve_dir[sizeof dir + sizeof "/www" - 1];
    snprintf(serve_dir, sizeof serve_dir, "%s/www", dir);
    if (mkdir(serve_dir, 0700) != 0)
        qp_fail(WHO ": cannot create %s: %s", serve_dir, strerror(errno));
    make_pki("ec", "-algorithm EC -pkeyopt ec_paramgen_curve:P-256");
    make_pki("ed", "-algorithm ED25519");
    run("printf '%%s' '" BODY "' > '%s/body.txt'", serve_dir);
    int port_ec = free_port();
    start_server(&servers[0], "ec", "P-256", port_ec, serve_dir);
    int port_ed = free_port();
    start_server(&servers[1], "ed", "X25519", port_ed, serve_dir);

    struct qp_guest *g = qp_start("tls-handshake", NULL);
    struct qp_serial *s = qp_serial(g, false);
    if (!qp_wait(s, "$ ok\n", 45.0, true)) {
        size_t len;
        const char *b = qp_buf(s, &len);
        qp_fail(WHO ": workspace did not start: %s", qp_tail(b, len, 1200));
    }
    char line[9000], want[64];
    snprintf(want, sizeof want, "HTTP 200 body bytes %zu\n", strlen(BODY));
    snprintf(line, sizeof line, "import /ec-ca.der %s", hex_file("ec-ca.der"));
    expect(s, line, "imported", 10.0);
    snprintf(line, sizeof line, "import /ed-ca.der %s", hex_file("ed-ca.der"));
    expect(s, line, "imported", 10.0);

    snprintf(line, sizeof line, "fetch-https 10.0.2.2 %d tls.test /ec-ca.der /body.txt", port_ec);
    expect(s, line, want, 30.0);
    snprintf(line, sizeof line, "fetch-https 10.0.2.2 %d tls.test /ed-ca.der /body.txt", port_ed);
    expect(s, line, want, 30.0);
    snprintf(line, sizeof line, "fetch-https 10.0.2.2 %d tls.test /ec-ca.der /body.txt", port_ed);
    expect(s, line, "HTTP transfer failed", 30.0);

    qp_stop(g);
    puts(WHO ": PASS");
    return 0;
}
