#include "SurfacePort.h"

#include <bsm/libbsm.h>
#include <servers/bootstrap.h>
#include <string.h>

typedef struct {
  mach_msg_header_t header;
  mach_msg_body_t body;
  mach_msg_port_descriptor_t surface;
  uint32_t page;
  uint32_t part;
} Message;

typedef struct {
  Message message;
  mach_msg_audit_trailer_t trailer;
  // Room for a message that isn't ours, so that its rights can be released.
  uint8_t rest[512];
} Received;

// Pictures of all pages wait here; the receiver takes them off the main thread.
static const mach_port_msgcount_t kQueue = 32;

mach_port_t surface_port_listen(const char *name) {
  mach_port_t port = MACH_PORT_NULL;
  if (bootstrap_check_in(bootstrap_port, name, &port) != KERN_SUCCESS) return MACH_PORT_NULL;
  mach_port_limits_t limits = {kQueue};
  mach_port_set_attributes(mach_task_self(), port, MACH_PORT_LIMITS_INFO, (mach_port_info_t)&limits,
                           MACH_PORT_LIMITS_INFO_COUNT);
  return port;
}

mach_port_t surface_port_connect(const char *name) {
  mach_port_t port = MACH_PORT_NULL;
  return bootstrap_look_up(bootstrap_port, name, &port) == KERN_SUCCESS ? port : MACH_PORT_NULL;
}

kern_return_t surface_port_send(mach_port_t to, uint32_t page, uint32_t part, mach_port_t surface) {
  Message message;
  memset(&message, 0, sizeof message);
  message.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0) | MACH_MSGH_BITS_COMPLEX;
  message.header.msgh_size = sizeof message;
  message.header.msgh_remote_port = to;
  message.body.msgh_descriptor_count = 1;
  message.surface.name = surface;
  message.surface.disposition = MACH_MSG_TYPE_COPY_SEND;
  message.surface.type = MACH_MSG_PORT_DESCRIPTOR;
  message.page = page;
  message.part = part;
  kern_return_t result = mach_msg(&message.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof message, 0,
                                  MACH_PORT_NULL, 0, MACH_PORT_NULL);
  if (result == MACH_SEND_TIMED_OUT) mach_msg_destroy(&message.header);
  // The message had a copy of the right, so ours goes on every path.
  mach_port_deallocate(mach_task_self(), surface);
  return result;
}

kern_return_t surface_port_receive(mach_port_t on, SurfacePicture *picture) {
  Received received;
  memset(&received, 0, sizeof received);
  mach_msg_header_t *header = &received.message.header;
  kern_return_t result = mach_msg(header,
                                  MACH_RCV_MSG | MACH_RCV_TIMEOUT | MACH_RCV_TRAILER_TYPE(MACH_MSG_TRAILER_FORMAT_0) |
                                      MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT),
                                  0, sizeof received, on, 0, MACH_PORT_NULL);
  if (result != KERN_SUCCESS) return result;
  if (header->msgh_size != sizeof(Message) || !(header->msgh_bits & MACH_MSGH_BITS_COMPLEX) ||
      received.message.body.msgh_descriptor_count != 1 || received.message.surface.type != MACH_MSG_PORT_DESCRIPTOR ||
      received.message.surface.disposition != MACH_MSG_TYPE_PORT_SEND) {
    mach_msg_destroy(header);
    return KERN_INVALID_ARGUMENT;
  }
  picture->page = received.message.page;
  picture->part = received.message.part;
  picture->surface = received.message.surface.name;
  picture->sender = audit_token_to_pid(received.trailer.msgh_audit);
  return KERN_SUCCESS;
}
