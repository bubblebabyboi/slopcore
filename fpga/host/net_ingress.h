// One nonblocking host-to-board transfer. No TAP, MMIO or SDK dependency.
#ifndef SLOP_NET_INGRESS_H
#define SLOP_NET_INGRESS_H
#include "net_frame.h"

#ifdef __cplusplus
extern "C" {
#endif

// Zero-initialize once. A nonzero frame.length owns the current mailbox slot.
struct slop_ingress {
  struct slop_frame frame;
  uint64_t published, malformed, aborted, errors;
  int fault;
};

// Read one Ethernet frame without FCS or packet-info header. A truncated
// packet must report at least capacity bytes. BUSY and ERROR consume nothing.
typedef enum slop_word_result (*slop_receive)(void *ctx, uint8_t *data,
                                              size_t capacity, size_t *length);
// OK publishes exactly once. BUSY does not publish. ERROR is indeterminate.
typedef enum slop_word_result (*slop_publish)(void *ctx, size_t length);

// ready means a slot is available for exclusive use, or an existing
// reservation can resume. Keep that reservation until DONE or recovery.
// budget counts word writes plus publication. At most one receive per call.
enum slop_frame_result slop_ingress_poll(struct slop_ingress *in, int ready, size_t budget,
                                         slop_receive receive, slop_put_word put,
                                         slop_publish publish, void *ctx);
// Recover only after the mailbox is quiescent. Keep cumulative statistics.
void slop_ingress_reset(struct slop_ingress *in);

#ifdef __cplusplus
}
#endif
#endif
