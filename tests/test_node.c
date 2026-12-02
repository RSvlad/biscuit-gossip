/*
 * test_node.c - node_run exit status (issue #36, D17).
 *
 *   0  orderly stop (`quit`, `leave`, SIGINT/SIGTERM)
 *   1  loop error (poll() failure / invalid UDP socket)
 *   3  JOIN exhausted (#9)
 *
 * Each case is set up so that node_run returns after at most one poll() with a
 * zero timeout: nothing sleeps.  stdin is /dev/null so the CLI sees EOF at once.
 */
#include <arpa/inet.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#include "check.h"
#include "net.h"
#include "node.h"
#include "util.h"

static void make_node(node_t *n, uint32_t id, const struct sockaddr_in *seed)
{
    config_t cfg;

    config_defaults(&cfg);
    cfg.bind_addr.sin_family = AF_INET;
    cfg.bind_addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    cfg.bind_addr.sin_port = 0;
    if (seed != NULL) {
        cfg.has_seed = true;
        cfg.seed_addr = *seed;
    }
    CHECK(node_init(n, &cfg, id, ROLE_MIXER) == 0);
}

/* `quit`: running already false -> 0, no LEAVE. */
static void test_quit_returns_0(void)
{
    static node_t n;

    make_node(&n, 1, NULL);
    n.running = false;
    CHECK_EQ_U64(node_run(&n), 0);
    CHECK_EQ_U64(n.exit_code, 0);
    CHECK_EQ_U64(n.stats.sent[MSG_LEAVE], 0);
    node_shutdown(&n);
}

/* `leave` (and SIGINT/SIGTERM, which set the same flags): orderly -> 0. */
static void test_leave_returns_0(void)
{
    static node_t n;

    make_node(&n, 2, NULL);
    node_request_leave(&n);
    CHECK_EQ_U64(node_run(&n), 0);
    CHECK_EQ_U64(n.exit_code, 0);
    CHECK(n.leaving);
    node_shutdown(&n);
}

/*
 * Loop error: the UDP socket is closed under the loop, so poll() reports
 * POLLNVAL on it -> 1.  leaving is set as well to check that no LEAVE is
 * attempted after an error (exit_code != 0 suppresses gossip_leave).
 */
static void test_invalid_socket_returns_1(void)
{
    static node_t n;
    int fd;

    make_node(&n, 3, NULL);
    fd = n.fd;
    net_close(fd); /* n.fd keeps the now-invalid descriptor number */

    CHECK_EQ_U64(node_run(&n), 1);
    CHECK_EQ_U64(n.exit_code, 1);
    CHECK(!n.running);
    CHECK_EQ_U64(n.stats.sent[MSG_LEAVE], 0);

    n.fd = -1; /* already closed; node_shutdown must not close a reused number */
    node_shutdown(&n);
}

/* Error wins over a pending orderly leave: still 1 and no LEAVE. */
static void test_error_beats_leave(void)
{
    static node_t n;

    make_node(&n, 4, NULL);
    net_close(n.fd);
    n.leaving = true; /* e.g. a `leave` typed right before the socket broke */

    CHECK_EQ_U64(node_run(&n), 1);
    CHECK_EQ_U64(n.stats.sent[MSG_LEAVE], 0);

    n.fd = -1;
    node_shutdown(&n);
}

/* JOIN exhausted: the tick after the last attempt gives up -> 3, no LEAVE (#9). */
static void test_join_exhausted_returns_3(void)
{
    static node_t n;
    struct sockaddr_in seed;

    memset(&seed, 0, sizeof seed);
    seed.sin_family = AF_INET;
    seed.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    seed.sin_port = htons(9); /* never contacted: all attempts are already used */

    make_node(&n, 5, &seed);
    n.join_tries = JOIN_MAX_TRIES;
    n.next_join_at = now_ms();

    CHECK_EQ_U64(node_run(&n), 3);
    CHECK_EQ_U64(n.exit_code, 3);
    CHECK(!n.leaving);
    CHECK_EQ_U64(n.stats.sent[MSG_JOIN], 0);
    CHECK_EQ_U64(n.stats.sent[MSG_LEAVE], 0);
    node_shutdown(&n);
}

int main(void)
{
    log_init(LOG_WARN, 0);
    rng_seed(42);
    if (freopen("/dev/null", "r", stdin) == NULL) { /* node_run polls stdin */
        CHECK(0);
    }

    test_quit_returns_0();
    test_leave_returns_0();
    test_invalid_socket_returns_1();
    test_error_beats_leave();
    test_join_exhausted_returns_3();

    TEST_MAIN_END();
}
