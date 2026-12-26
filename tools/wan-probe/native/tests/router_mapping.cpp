// SPDX-License-Identifier: GPL-3.0-only
// Exercise the same lease lifecycle used by QUIC without touching the router.
#include "router_lease.h"
#include <plum/plum.h>
#include <cstdio>
#include <cstring>
#include <stdexcept>

namespace {
void check(bool ok, const char *why) {
    if (!ok) throw std::runtime_error(why);
}
const char *interface_ip = "192.168.7.2";
const char *external_ip = "93.184.216.34";
int requests = 0, released = 0, cleaned = 0, queries = 0, starts = 0;
uint16_t reported_port = 32123;
plum_state_t router_state = PLUM_STATE_SUCCESS;
}

extern "C" {
int plum_init(const plum_config_t *cfg) {
    check(cfg->dummytls_domain == nullptr, "unexpected external service");
    ++starts;
    return 0;
}
int plum_cleanup() { ++cleaned; return 0; }
int plum_get_local_address(char *out, size_t len) {
    return snprintf(out, len, "%s", interface_ip);
}
int plum_create_mapping(const plum_mapping_t *m, plum_mapping_callback_t) {
    check(m->protocol == PLUM_IP_PROTOCOL_UDP && m->internal_port == 32123, "wrong local ICE socket");
    ++requests;
    return 7;
}
int plum_query_mapping(int id, plum_state_t *state, plum_mapping_t *m) {
    check(id == 7, "wrong mapping");
    ++queries;
    *state = router_state;
    m->protocol = PLUM_IP_PROTOCOL_UDP;
    m->mapping_protocol = PLUM_MAPPING_PROTOCOL_UPNP;
    m->internal_port = reported_port;
    m->external_port = 51234;
    snprintf(m->external_host, sizeof(m->external_host), "%s", external_ip);
    return 0;
}
int plum_destroy_mapping(int id) { check(id == 7, "wrong release"); ++released; return 0; }
}

int main() {
    char address[16]{};
    uint16_t port{};
    check(fl_router_local(address) == 1 && !strcmp(address, interface_ip), "missing LAN interface");
    interface_ip = "93.184.216.34";
    check(fl_router_local(address) == 0, "public interface needs no lease");
    check(!fl_router_start(80) && !requests && !starts, "reserved port accepted");

    auto first = fl_router_start(32123);
    auto second = fl_router_start(32123);
    check(first && second && starts == 1 && requests == 2 && !queries, "overlapping discovery");
    check(fl_router_snapshot(first, address, &port) && port == 51234 && !strcmp(address, external_ip),
          "external mapping missing");
    fl_router_cancel(first);
    fl_router_cancel(first);
    fl_router_release(first);
    check(released == 1 && !cleaned, "cancel released a sibling's lease");
    fl_router_release(second);
    check(cleaned == 1 && released == 2, "last release leaked a lease");

    auto rejected = [&] {
        auto lease = fl_router_start(32123);
        const int before = queries;
        check(lease && !fl_router_snapshot(lease, address, &port), "invalid mapping accepted");
        check(!fl_router_snapshot(lease, address, &port) && queries == before + 1,
              "cancelled lease polled again");
        fl_router_release(lease);
        check(requests == released && starts == cleaned, "invalid mapping leaked");
    };
    router_state = PLUM_STATE_PENDING;
    rejected();
    router_state = PLUM_STATE_SUCCESS;
    reported_port = 33333;
    rejected();
    reported_port = 32123;
    external_ip = "100.64.0.10";
    rejected();
}
