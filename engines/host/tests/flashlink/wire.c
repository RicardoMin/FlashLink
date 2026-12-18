// SPDX-License-Identifier: GPL-3.0-only
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "Input.h"
#include "RtpAudioQueue.h"
#include "Rtsp.h"
#include "rs.h"

// The same assertions must hold for the header sets used on both sides.
_Static_assert(sizeof(RTP_PACKET) == 12 && offsetof(RTP_PACKET, timestamp) == 4, "RTP");
_Static_assert(sizeof(NV_VIDEO_PACKET) == 16 && offsetof(NV_VIDEO_PACKET, fecInfo) == 12, "video FEC");
_Static_assert(sizeof(AUDIO_FEC_HEADER) == 12 && offsetof(AUDIO_FEC_HEADER, baseTimestamp) == 4, "audio FEC");
_Static_assert(sizeof(NV_KEYBOARD_PACKET) == 14 && offsetof(NV_KEYBOARD_PACKET, keyCode) == 9, "keyboard");
_Static_assert(sizeof(SS_CONTROLLER_TOUCH_PACKET) == 28 &&
               offsetof(SS_CONTROLLER_TOUCH_PACKET, pointerId) == 12, "controller touch");
_Static_assert(RTPA_DATA_SHARDS == 4 && RTPA_FEC_SHARDS == 2, "audio matrix");
#ifdef FLASHLINK_HOST_VECTOR
_Static_assert(offsetof(NV_VIDEO_PACKET, extraFlags) == 9, "host LTR flag");
_Static_assert(offsetof(SS_CONTROLLER_TOUCH_PACKET, touchpadIndex) == 11, "host touchpad index");
#else
_Static_assert(offsetof(NV_VIDEO_PACKET, reserved) == 9, "client reserved byte");
_Static_assert(offsetof(SS_CONTROLLER_TOUCH_PACKET, zero) + 1 == 11, "client reserved touch byte");
#endif

// Platform.h disables assert() outside LC_DEBUG builds.
#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #expr); exit(1); \
} } while (0)

static void check_rtsp(void) {
    char request[] = "SETUP streamid=video/0/0 RTSP/1.0\r\nCSeq: 7\r\nTransport: unicast\r\n\r\n";
    RTSP_MESSAGE msg;
    CHECK(parseRtspMessage(&msg, request, sizeof(request) - 1) == RTSP_ERROR_SUCCESS);
    CHECK(msg.type == TYPE_REQUEST && msg.sequenceNumber == 7);
    CHECK(strcmp(msg.message.request.command, "SETUP") == 0);
    CHECK(strcmp(msg.message.request.target, "streamid=video/0/0") == 0);
    int size;
    char *encoded = serializeRtspMessage(&msg, &size);
    CHECK(encoded && size == sizeof(request) - 1 && memcmp(encoded, request, size) == 0);
    free(encoded);
    freeMessage(&msg);

    char response[] = "RTSP/1.0 200 OK\r\nCSeq: 7\r\nContent-Length: 5\r\n\r\nv=0\r\n";
    CHECK(parseRtspMessage(&msg, response, sizeof(response) - 1) == RTSP_ERROR_SUCCESS);
    CHECK(msg.type == TYPE_RESPONSE && msg.message.response.statusCode == 200);
    CHECK(msg.payloadLength == 5 && memcmp(msg.payload, "v=0\r\n", 5) == 0);
    freeMessage(&msg);
}

enum { VIDEO_DATA = 8, MAX_BYTES = 1024, PARITY = 2, MAX_SHARDS = VIDEO_DATA + PARITY };

static void check_fec(FILE *vectors, int data, int bytes) {
    int total = data + PARITY;
    uint8_t storage[MAX_SHARDS][MAX_BYTES] = {0};
    uint8_t *shards[MAX_SHARDS];
    for (int i = 0; i < total; i++) shards[i] = storage[i];
    for (int i = 0; i < data; i++) {
        for (int j = 0; j < bytes; j++) shards[i][j] = (uint8_t)(61 * i + j * (13 + i * 2) + (j >> 3));
    }

    reed_solomon *rs = reed_solomon_new(data, PARITY);
    CHECK(rs != NULL);
    if (data == RTPA_DATA_SHARDS) {
        // Audio uses the fixed matrix in stream.cpp and RtpAudioQueue.c.
        const uint8_t audio[] = {0x77, 0x40, 0x38, 0x0e, 0xc7, 0xa7, 0x0d, 0x6c};
#ifdef FLASHLINK_HOST_VECTOR
        memcpy(rs->p, audio, sizeof(audio));
#else
        memcpy(rs->m + data * data, audio, sizeof(audio));
        memcpy(rs->parity, audio, sizeof(audio));
#endif
    }
#ifdef FLASHLINK_HOST_VECTOR
    CHECK(reed_solomon_encode(rs, shards, total, bytes) == 0);
    for (int i = data; i < total; i++) CHECK(fwrite(shards[i], bytes, 1, vectors) == 1);
#else
    for (int i = data; i < total; i++) CHECK(fread(shards[i], bytes, 1, vectors) == 1);
    // Lose every pair containing at least one data shard, including data + parity.
    uint8_t original[MAX_SHARDS][MAX_BYTES];
    memcpy(original, storage, sizeof(storage));
    for (int i = 0; i < data; i++) {
        for (int j = i + 1; j < total; j++) {
            uint8_t missing[MAX_SHARDS] = {0};
            missing[i] = missing[j] = 1;
            memcpy(storage, original, sizeof(storage));
            memset(shards[i], 0, bytes);
            memset(shards[j], 0, bytes);
            CHECK(reed_solomon_reconstruct(rs, shards, missing, total, bytes) == 0);
            CHECK(memcmp(storage, original, data * sizeof(storage[0])) == 0);
        }
    }
    uint8_t missing[MAX_SHARDS] = {1, 1, 1};
    CHECK(reed_solomon_reconstruct(rs, shards, missing, total, bytes) != 0);
#endif
    reed_solomon_release(rs);
}

int main(int argc, char **argv) {
    CHECK(argc == 2);
    check_rtsp();
    reed_solomon_init();
#ifdef FLASHLINK_HOST_VECTOR
    FILE *vectors = fopen(argv[1], "wb");
#else
    FILE *vectors = fopen(argv[1], "rb");
#endif
    CHECK(vectors != NULL);
    check_fec(vectors, RTPA_DATA_SHARDS, 240);
    check_fec(vectors, VIDEO_DATA, MAX_BYTES);
    CHECK(fclose(vectors) == 0);
    return 0;
}
