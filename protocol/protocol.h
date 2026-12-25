#ifndef DT_PROTOCOL_H
#define DT_PROTOCOL_H

#include <stdint.h>
#include <stddef.h>
#include <string.h>

#define DT_VIDEO_PORT 27183
#define DT_INPUT_PORT 27184
#define DT_PROTOCOL_VERSION 1

#define DT_HANDSHAKE_SIZE 24
#define DT_CONFIG_SIZE 32
#define DT_FRAME_HEADER_SIZE 28
#define DT_INPUT_PACKET_SIZE 32

#define DT_MAGIC_TABLET "DTAB"
#define DT_MAGIC_MAC    "DTMC"

#define DT_FRAME_TYPE_VIDEO  0x01
#define DT_FRAME_TYPE_STATUS 0x02

#define DT_FRAME_FLAG_KEYFRAME 0x01

#define DT_CONFIG_FLAG_CAPTURE_ACTIVE 0x01
#define DT_CONFIG_FLAG_AX_TRUSTED     0x02
#define DT_CONFIG_FLAG_TEST_PATTERN   0x04

#define DT_INPUT_PEN_HOVER      0x10
#define DT_INPUT_PEN_DOWN       0x11
#define DT_INPUT_PEN_MOVE       0x12
#define DT_INPUT_PEN_UP         0x13
#define DT_INPUT_PEN_HOVER_EXIT 0x14
#define DT_INPUT_PAN_DELTA      0x20
#define DT_INPUT_REQ_KEYFRAME   0x21
#define DT_INPUT_METRICS_REPORT 0x22
#define DT_INPUT_SNAP_VIEWPORT  0x23

#define DT_QUADRANT_TOP_LEFT     0
#define DT_QUADRANT_TOP_RIGHT    1
#define DT_QUADRANT_BOTTOM_LEFT  2
#define DT_QUADRANT_BOTTOM_RIGHT 3

#define DT_TOOL_STYLUS 1
#define DT_TOOL_ERASER 2

static inline uint16_t dt_read_be16(const uint8_t *p) {
    return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static inline uint32_t dt_read_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) |
           ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8)  |
           ((uint32_t)p[3]);
}

static inline uint64_t dt_read_be64(const uint8_t *p) {
    return ((uint64_t)dt_read_be32(p) << 32) | (uint64_t)dt_read_be32(p + 4);
}

static inline float dt_read_be_f32(const uint8_t *p) {
    uint32_t u = dt_read_be32(p);
    float f;
    memcpy(&f, &u, sizeof(f));
    return f;
}

static inline void dt_write_be16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)((v >> 8) & 0xFF);
    p[1] = (uint8_t)(v & 0xFF);
}

static inline void dt_write_be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)((v >> 24) & 0xFF);
    p[1] = (uint8_t)((v >> 16) & 0xFF);
    p[2] = (uint8_t)((v >> 8) & 0xFF);
    p[3] = (uint8_t)(v & 0xFF);
}

static inline void dt_write_be64(uint8_t *p, uint64_t v) {
    dt_write_be32(p, (uint32_t)(v >> 32));
    dt_write_be32(p + 4, (uint32_t)(v & 0xFFFFFFFFULL));
}

static inline void dt_write_be_f32(uint8_t *p, float f) {
    uint32_t u;
    memcpy(&u, &f, sizeof(u));
    dt_write_be32(p, u);
}

#endif /* DT_PROTOCOL_H */
