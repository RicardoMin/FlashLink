#ifndef FLASHLINK_CLIENT_H
#define FLASHLINK_CLIENT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ---- C ABI v1: single local player seat (preserved for Dart FFI & Android) ---- */

uint32_t fl_client_abi_version(void);
/* Positive attempt ID, -1 invalid address, -2 busy, -3 unavailable. */
int64_t fl_client_begin(const uint8_t *host, size_t length);
/* Copies UTF-8 without a trailing NUL; returns byte count or 0. */
int32_t fl_client_target(int64_t attempt, uint8_t *out, size_t capacity);
/* 0 idle, 1 launching, 2 native player UI foreground, -3 unavailable. */
int32_t fl_client_phase(void);
/* 1 opened, 2 returned, 3 failed; returns 1 when accepted, 0 otherwise. */
int32_t fl_client_event(int64_t attempt, int32_t event);

/* ---- Additive Unified Client Core & Session C ABI v1 (Issue #146) ---- */

uint32_t fl_client_session_abi_version(void);

#define FL_CLIENT_FINGERPRINT_HEX_LEN       64
#define FL_CLIENT_CONFIRMATION_CODE_LEN     19
#define FL_CLIENT_PAIR_CODE_LEN             8
#define FL_CLIENT_PAIR_CODE_FORMATTED_LEN   9
#define FL_CLIENT_DISCOVERY_NAME_MAX_BYTES  400
#define FL_CLIENT_DISCOVERY_PACKET_MAX_BYTES 512

/* Session action results. Positive values from prepare are attempt generations;
 * positive values from event / finished / preparation_failed are absolute recovery
 * deadline timestamps in caller monotonic milliseconds. */
#define FL_CLIENT_ACTION_IGNORED     0
#define FL_CLIENT_ACTION_ACCEPTED    (-1)
#define FL_CLIENT_ACTION_EXPIRED     (-2)
#define FL_CLIENT_ACTION_STOP        (-3)
#define FL_CLIENT_ACTION_TRY_BRIDGE  (-4)
#define FL_CLIENT_ACTION_TRY_RELAY   (-5)
#define FL_CLIENT_ACTION_TRY_ADDRESS (-6)

/* Preparation modes for fl_client_session_prepare. */
#define FL_CLIENT_PREPARE_CONNECT   1
#define FL_CLIENT_PREPARE_RETRY     2
#define FL_CLIENT_PREPARE_RETRY_DUE 3
#define FL_CLIENT_PREPARE_REPREPARE 4

/* Playback routes for fl_client_session_open_link. */
#define FL_CLIENT_ROUTE_DIRECT 1
#define FL_CLIENT_ROUTE_PUBLIC 2
#define FL_CLIENT_ROUTE_BRIDGE 3
#define FL_CLIENT_ROUTE_ONCE   4

/* Preparation failure kinds for fl_client_session_preparation_failed and bridge probe. */
#define FL_CLIENT_PREP_FAIL_SETUP           1
#define FL_CLIENT_PREP_FAIL_TRANSPORT       2
#define FL_CLIENT_PREP_FAIL_IDENTITY        3
#define FL_CLIENT_PREP_FAIL_REVOKED         4
#define FL_CLIENT_PREP_FAIL_PAIRING_TIMEOUT 5

/* Player & timer events for fl_client_session_event. */
#define FL_CLIENT_EVENT_CONNECTED       1
#define FL_CLIENT_EVENT_FIRST_FRAME     2
#define FL_CLIENT_EVENT_NETWORK_ERROR   3
#define FL_CLIENT_EVENT_PLAYER_ERROR    4
#define FL_CLIENT_EVENT_USER_CLOSED     5
#define FL_CLIENT_EVENT_EXPIRE_PLAYER   6
#define FL_CLIENT_EVENT_EXPIRE_RECOVERY 7

/* Fallback paths. */
#define FL_CLIENT_FALLBACK_NONE    0
#define FL_CLIENT_FALLBACK_ADDRESS 1
#define FL_CLIENT_FALLBACK_BRIDGE  2
#define FL_CLIENT_FALLBACK_RELAY   3

/* Session snapshot phases. */
#define FL_CLIENT_SESSION_PHASE_IDLE              0
#define FL_CLIENT_SESSION_PHASE_PREPARING         1
#define FL_CLIENT_SESSION_PHASE_AUTHORIZING       2
#define FL_CLIENT_SESSION_PHASE_STARTING          3
#define FL_CLIENT_SESSION_PHASE_WAITING_FOR_FRAME 4
#define FL_CLIENT_SESSION_PHASE_PLAYING           5
#define FL_CLIENT_SESSION_PHASE_STOPPING          6
#define FL_CLIENT_SESSION_PHASE_RELEASING         7
#define FL_CLIENT_SESSION_PHASE_SWITCHING         8
#define FL_CLIENT_SESSION_PHASE_BACKOFF           9
#define FL_CLIENT_SESSION_PHASE_FINISHED          10

/* Session snapshot link paths. */
#define FL_CLIENT_PATH_NONE          0
#define FL_CLIENT_PATH_LAN           1
#define FL_CLIENT_PATH_IP            2
#define FL_CLIENT_PATH_PUBLIC        3
#define FL_CLIENT_PATH_DIRECT_UDP    4
#define FL_CLIENT_PATH_ICE_DIRECT    5
#define FL_CLIENT_PATH_IPV4          6
#define FL_CLIENT_PATH_IPV6          7
#define FL_CLIENT_PATH_PERSONAL_TURN 8
#define FL_CLIENT_PATH_UNKNOWN       9

/* Session snapshot link carriers. */
#define FL_CLIENT_CARRIER_NONE      0
#define FL_CLIENT_CARRIER_NATIVE    1
/* Value 2 is reserved. Never reuse retired carrier identifiers. */
#define FL_CLIENT_CARRIER_QUIC_V2   3

/* Session snapshot failure categories. */
#define FL_CLIENT_FAILURE_NONE            0
#define FL_CLIENT_FAILURE_CANCELLED       1
#define FL_CLIENT_FAILURE_EXPIRED         2
#define FL_CLIENT_FAILURE_PAIRING_TIMEOUT 3
#define FL_CLIENT_FAILURE_IDENTITY        4
#define FL_CLIENT_FAILURE_REVOKED         5
#define FL_CLIENT_FAILURE_MISSING_PAIRING 6
#define FL_CLIENT_FAILURE_DESKTOP_MISSING 7
#define FL_CLIENT_FAILURE_BUSY            8
#define FL_CLIENT_FAILURE_SETUP           9
#define FL_CLIENT_FAILURE_PROTOCOL        10
#define FL_CLIENT_FAILURE_PLAYER          11
#define FL_CLIENT_FAILURE_NETWORK         12
#define FL_CLIENT_FAILURE_CHANNEL         13

/* Peer verification status codes. */
#define FL_CLIENT_PEER_IDENTITY_ERROR 0
#define FL_CLIENT_PEER_OK             1
#define FL_CLIENT_PEER_REVOKED        2

/* Desktop selection status codes. */
#define FL_CLIENT_DESKTOP_MISSING 0
#define FL_CLIENT_DESKTOP_LAUNCH  1
#define FL_CLIENT_DESKTOP_RESUME  2
#define FL_CLIENT_DESKTOP_BUSY    3

/* Temporary WAN pairing bridge probe decisions. */
#define FL_CLIENT_BRIDGE_FAILED         0
#define FL_CLIENT_BRIDGE_RESTORE        1
#define FL_CLIENT_BRIDGE_AUTHORIZE      2
#define FL_CLIENT_BRIDGE_IDENTITY_ERROR 3
#define FL_CLIENT_BRIDGE_REVOKED        4

typedef struct FlClientDiscoveredHost {
    uint16_t port;
    uint16_t name_len;
    uint8_t address[4];
    uint8_t id[65];    /* 64 lowercase hex chars + NUL */
    uint8_t name[401]; /* UTF-8 host name (<= 100 Unicode scalars) + NUL */
    uint8_t reserved[2];
} FlClientDiscoveredHost;

typedef struct FlClientAppEntry {
    int32_t id;
    const uint8_t *name;
    size_t name_len;
} FlClientAppEntry;

typedef struct FlClientSessionSnapshot {
    uint64_t session_id;
    uint64_t attempt_generation;
    int32_t phase;
    int32_t switching_to;
    int32_t path;
    int32_t carrier;
    int32_t failure;
    int32_t retry_count;
    int64_t deadline_ms;     /* 0 when no active recovery deadline */
    int64_t retry_at_ms;     /* -1 when no retry is scheduled */
    uint8_t can_retry;       /* 0 or 1; 0 when needs_pair_code is 1 */
    uint8_t can_cancel;      /* 0 or 1 */
    uint8_t needs_pair_code; /* 0 or 1 */
    uint8_t reserved[5];
} FlClientSessionSnapshot;

/* ---- Discovery, identity, pairing & routing helpers ---- */

/* Authenticated capabilities reply. Returns normalized line length (including LF,
 * no NUL) or -1 for invalid input or insufficient capacity. Allow 256 bytes. */
int32_t fl_client_parse_capabilities(
    const uint8_t *input, size_t len, uint8_t *out, size_t capacity
);

/* Parses and filters a LAN discovery UDP reply. Returns 1 on valid match, 0 otherwise. */
int32_t fl_client_parse_discovery(
    const uint8_t *packet,
    size_t packet_len,
    const uint8_t *nonce,
    size_t nonce_len,
    const uint8_t *source_ipv4,
    const uint8_t *expected_id,
    size_t expected_id_len,
    FlClientDiscoveredHost *out_host
);

/* Computes lowercase SHA-256 hex fingerprint (64 bytes, no NUL). Returns 64 or 0. */
int32_t fl_client_certificate_fingerprint(
    const uint8_t *der,
    size_t der_len,
    uint8_t *out,
    size_t capacity
);

/* Returns 1 when der matches expected lowercase 64-hex fingerprint, 0 otherwise. */
int32_t fl_client_verify_certificate(
    const uint8_t *expected_id,
    size_t expected_id_len,
    const uint8_t *der,
    size_t der_len
);

/* Formats "XXXX XXXX XXXX 1234" confirmation code (19 bytes, no NUL). Returns 19 or 0. */
int32_t fl_client_confirmation_code(
    const uint8_t *host_id,
    size_t host_id_len,
    const uint8_t *pin,
    size_t pin_len,
    uint8_t *out,
    size_t capacity
);

/* Returns FL_CLIENT_PEER_OK, FL_CLIENT_PEER_REVOKED, or FL_CLIENT_PEER_IDENTITY_ERROR. */
int32_t fl_client_peer_status(uint8_t same_device, uint8_t paired);

/* Compares expected and actual peer UUIDs and paired flag; returns FL_CLIENT_PEER_*. */
int32_t fl_client_verify_peer(
    const uint8_t *expected_uuid,
    size_t expected_uuid_len,
    const uint8_t *actual_uuid,
    size_t actual_uuid_len,
    uint8_t paired
);

/* Normalizes an 8-character WAN pair code (no NUL). Returns 8 or 0. */
int32_t fl_client_normalize_pair_code(
    const uint8_t *raw,
    size_t raw_len,
    uint8_t *out,
    size_t capacity
);

/* Normalizes and formats "XXXX-XXXX" WAN pair code (9 bytes, no NUL). Returns 9 or 0. */
int32_t fl_client_format_pair_code(
    const uint8_t *raw,
    size_t raw_len,
    uint8_t *out,
    size_t capacity
);

/* Decides temporary WAN pairing bridge probe outcome. failure_kind: 0=status, 1..4=prep fail. */
int32_t fl_client_bridge_probe_decision(
    const uint8_t *saved_uuid,
    size_t saved_uuid_len,
    const uint8_t *actual_uuid,
    size_t actual_uuid_len,
    uint8_t paired,
    int32_t failure_kind
);

/* Returns bounded post-pairing signaling registration retry delay in ms, or -1 to stop. */
int64_t fl_client_registration_retry_delay(
    uint8_t just_paired,
    int32_t http_status,
    int64_t elapsed_ms
);

/* Selects Desktop app from host app list; writes app ID to *out_app_id and returns FL_CLIENT_DESKTOP_*. */
int32_t fl_client_select_desktop(
    int32_t running_app_id,
    const FlClientAppEntry *apps,
    size_t app_count,
    int32_t *out_app_id
);

/* Returns unified known-address priority rank (lower tries first). */
int32_t fl_client_address_priority(
    uint8_t on_link,
    uint8_t recent,
    uint8_t manual,
    uint8_t private_v4
);

/* Returns 1 when direct address probing is allowed, 0 otherwise. */
int32_t fl_client_try_addresses(uint8_t bridge_only, uint8_t relay_only);

/* Returns backoff delay in ms for step within remaining_ms, or -1 if it does not fit. */
int64_t fl_client_retry_delay(int32_t step, int64_t remaining_ms, uint8_t immediate);

/* ---- Seat-scoped lifecycle session & one-time WAN pair code ---- */

/* Stages a one-time WAN pair code on an idle seat before first prepare. Returns 1 or 0. */
int32_t fl_client_session_stage_pair_code(
    int64_t request,
    const uint8_t *raw_code,
    size_t raw_len
);

/* Redeems the staged one-time pair code exactly once during Preparing (8 bytes, no NUL). Returns 8 or 0. */
int32_t fl_client_session_redeem_pair_code(
    int64_t request,
    int64_t attempt,
    uint8_t *out,
    size_t capacity
);

/* Commits paired host identity on the active attempt, discarding any staged code. Returns 1 or 0. */
int32_t fl_client_session_commit_pairing(
    int64_t request,
    int64_t attempt,
    const uint8_t *host_id,
    size_t host_id_len,
    const uint8_t *host_name,
    size_t host_name_len
);

/* Copies committed 64-char host fingerprint (no NUL). Returns byte count or 0. */
int32_t fl_client_session_committed_host_id(
    int64_t request,
    uint8_t *out,
    size_t capacity
);

/* Copies committed host name UTF-8 (no NUL). Returns byte count or 0. */
int32_t fl_client_session_committed_host_name(
    int64_t request,
    uint8_t *out,
    size_t capacity
);

/* Advances session preparation (FL_CLIENT_PREPARE_*). Returns generation > 0 or FL_CLIENT_ACTION_*. */
int64_t fl_client_session_prepare(
    int64_t request,
    int64_t previous_attempt,
    int32_t mode,
    int64_t now_ms
);

/* Transitions Preparing -> Authorizing when permitted. Returns 1 or 0. */
int32_t fl_client_session_authorizing(int64_t request, int64_t attempt);

/* Admits a verified playback link. Returns FL_CLIENT_ACTION_ACCEPTED, EXPIRED, or IGNORED. */
int64_t fl_client_session_open_link(
    int64_t request,
    int64_t attempt,
    int32_t route,
    int64_t now_ms,
    const uint8_t *selected,
    size_t selected_len
);

/* Reports preparation failure (FL_CLIENT_PREP_FAIL_*) and optional fallback (FL_CLIENT_FALLBACK_*). */
int64_t fl_client_session_preparation_failed(
    int64_t request,
    int64_t attempt,
    int64_t now_ms,
    int32_t kind,
    int32_t alternative
);

/* Reports a player or expiry event (FL_CLIENT_EVENT_*). */
int64_t fl_client_session_event(
    int64_t request,
    int64_t attempt,
    int32_t kind,
    int64_t now_ms,
    uint8_t relay_available
);

/* Returns 1 while the given attempt owns an admitted player, 0 otherwise. */
int32_t fl_client_session_active(int64_t request, int64_t attempt);

/* Acknowledges player teardown and channel release. */
int64_t fl_client_session_finished(
    int64_t request,
    int64_t attempt,
    int64_t now_ms,
    uint8_t resume,
    uint8_t immediate_relay
);

/* Cancels a non-playing attempt and releases its channel if needed. */
int64_t fl_client_session_cancel(int64_t request, int64_t attempt, int64_t now_ms);

/* Reads an atomic snapshot for (request, attempt). Returns 1 on success, 0 if stale or invalid. */
int32_t fl_client_session_snapshot(
    int64_t request,
    int64_t attempt,
    FlClientSessionSnapshot *out_snapshot
);

/* Optional gamestream feature. These blocking calls return bytes written or a
 * negative error. Store identity bytes only in protected, device-local storage.
 * notify runs synchronously, returning 1 for success or 0 for failure. Kind 1
 * displays the confirmation code. Kind 2 persists the opaque host record after
 * authorization commits, even if the UI has requested cancellation.
 * All buffers, including callback data, are borrowed only for the call.
 * Provide 16384 bytes for identity, 8192 for launch. A new pairing requires a
 * zero-length record. A reconnect requires the stored record and its identity.
 * Optional input wan:true requires apple-wan and a paired record. address/port
 * still identify the saved LAN endpoint for launch and control. For a WAN-only
 * grant use "" for address and "wan.invalid" for the seat. just_paired:true
 * allows bounded registration retries only for the first WAN launch. Only the core
 * selects the bridge. Optional network is the validated object below. Only a
 * relay handoff or recovery may set force_relay:true (never with just_paired).
 * A bridged WAN result adds wan:true, relay, relay_available, local_base, remote_base and
 * signed port_offset = local_base - remote_base. Its RTSP URL is loopback in
 * remote port space. Translate the RTSP port exactly once before playback.
 * For a paired LAN probe only, smart:true distinguishes an unreachable
 * server before launch. Never switch routes on identity or permission errors.
 * Optional network.endpoint pins an explicit signed QUIC IP:port (no relay).
 * Optional network.native names one user-configured GameStream host and
 * optional base port. Probe with pinned TLS before bridge setup, never for
 * relay-only or just_paired. A verified address returns wan:true, native:true,
 * native_base and a numeric address. Use the public "ip" path with no offset.
 * Bridged WAN may return fixed:true and nonnegative ice_ms and quic_ms.
 * Optional audio {route:controller|host|both,after:sync|mute,volume:0..100,
 * muted:bool} negotiates host control. Result audio_capability is 0 for a
 * legacy host, 1 for ordered reports, 2 for pre-launch mute support.
 * Errors: -1 invalid, -2 identity, -3 revoked, -4 transport, -5 authorization,
 * -6 storage, -7 missing Desktop, -8 busy, -9 cancelled, -10 protocol,
 * -11 WAN setup, -12 direct path unavailable, -13 host offline,
 * -16 relay network, -17 invalid signaling profile, -18 invalid TURN,
 * -19 direct launch transport lost with unused relay (ask session policy
 * before retrying), -20 relay setup, -21 signaling network failure.
 * -22 audio in use, -23 audio negotiation failed, -24 smart LAN unavailable,
 * -25 invalid fixed endpoint, -26 invalid GameStream endpoint,
 * -27 a capable computer did not confirm mute (do not offer a bypass),
 * -28 required QUIC host capability absent, -29 signaling rejected the
 * request (401), -30 incompatible signaling capabilities, -31 rate limited.
 * These four errors also apply to WAN pairing and never authorize a retry.
 * Launch and pair input max 65536 bytes. */
int32_t fl_client_lan_identity(uint8_t *out, size_t capacity);
typedef int32_t (*FlLanNotify)(void *context, int32_t kind, const uint8_t *data, size_t len);
int32_t fl_client_lan_launch(
    int64_t request, int64_t attempt, const uint8_t *input, size_t input_len,
    const uint8_t *identity, size_t identity_len, const uint8_t *record, size_t record_len,
    void *context, FlLanNotify notify, uint8_t *out, size_t capacity
);
void fl_client_lan_cancel(int64_t request, int64_t attempt);

/* Non-blocking observation of the active Apple WAN player, never a retry
 * decision. No sample for LAN, stale generations, teardown or a busy tunnel.
 * Only network loss and timeout are recoverable. Consult session_event and
 * wait for session_finished before starting any other attempt. */
#define FL_CLIENT_WAN_NO_SAMPLE 0
#define FL_CLIENT_WAN_READY 1
#define FL_CLIENT_WAN_DIRECT_WITH_RELAY 2
#define FL_CLIENT_WAN_LOST (-1)
#define FL_CLIENT_WAN_ENDED (-2)
int32_t fl_client_wan_playback_state(int64_t request, int64_t attempt);

/* Offline validation of a per-host network JSON object, max 65536 bytes.
 * mode: direct | auto | relay, profile?: pinned signaling JSON string,
 * address, username, password: TURN/UDP strings. Never log these inputs.
 * Returns 1 on success or a negative error as above. */
int32_t fl_client_wan_validate(const uint8_t *input, size_t input_len);

/* Single-use WAN pairing, never a stream. Begin with the logical seat
 * "pair.invalid", stage the code, then prepare. Input is {device_name,network?}.
 * Auto pairs directly without replay. Only explicit relay mode pairs via TURN.
 * Supply a new client identity. The staged code is consumed inside Rust.
 * Synchronous notify returns 1 to accept, 0 to refuse. Kind 3 receives the
 * host fingerprint before the offer (refuse existing grants). Kind 1 shows
 * the confirmation code. Kind 2 commits {id,name,port,record} as JSON with
 * the identity, even after late cancellation. Do not retain borrowed bytes.
 * Cancel via fl_client_lan_cancel. After return release this seat before
 * opening a new paired connection. 1 = saved, negative errors as above,
 * -14 invalid/expired code, -15 already paired. */
int32_t fl_client_wan_pair(
    int64_t request, int64_t attempt, const uint8_t *input, size_t input_len,
    const uint8_t *identity, size_t identity_len, void *context, FlLanNotify notify
);

/* One blocking control exchange for this launch's playing attempt. Supply the
 * same protected identity and record used to launch, and 32768 output bytes.
 * The required synchronous callback returns nonzero to cancel. No callback or
 * buffer is retained. Returns JSON bytes written or a negative LAN error.
 * Input: {id,address,port,action,display_id?,width?,height?}. Only select
 * takes display_id. Only virtual takes width and height, both required.
 * Actions: heartbeat, query, on, off, leave_restore, leave_lock, list,
 * select, desktop (query the Windows primary), virtual (resize in privacy).
 * live, end and handoff require sample (same shape as audio) and negotiated
 * audio. shortcut takes capture {verb:start|poll|cancel,token:32 lower hex}.
 * cover takes known {poster,motion} (lowercase SHA256 or "-"). Only cover
 * may use request=attempt=0 for an authenticated LAN read. Provide 2621952
 * bytes. Binary output is EMPTY, PENDING, DENIED or OK <poster> <len> <motion>
 * <len> followed by LF and the two payloads. A matching digest omits bytes.
 * Other output: {status,reason?,current?,displays?:[{id,name}],desktop?,vk?,modifiers?}.
 * A desktop is {size,isVirtual,modes:[...]}. Each size is {width,height}. */
typedef int32_t (*FlLanCancelled)(void *context);
int32_t fl_client_lan_control(
    int64_t request, int64_t attempt, const uint8_t *input, size_t input_len,
    const uint8_t *identity, size_t identity_len, const uint8_t *record, size_t record_len,
    void *context, FlLanCancelled cancelled, uint8_t *out, size_t capacity
);

#ifdef __cplusplus
}
#endif
#endif
