// Tako patch: hands pictures (IOSurfaces) from one process to another without copying them. The
// receiver makes a port under a name only the other process is told, and is told by the kernel which
// process each picture came from.

#ifndef SURFACE_PORT_H_
#define SURFACE_PORT_H_

#include <mach/mach.h>
#include <stdint.h>
#include <sys/types.h>

typedef struct {
  /// Which page, and which part of it, as the sender says.
  uint32_t page;
  uint32_t part;
  /// A send right for IOSurfaceLookupFromMachPort; the receiver releases it.
  mach_port_t surface;
  /// The sender, as the kernel says.
  pid_t sender;
} SurfacePicture;

/// A port to receive on, or MACH_PORT_NULL.
mach_port_t surface_port_listen(const char *name);
/// A port to send to, or MACH_PORT_NULL.
mach_port_t surface_port_connect(const char *name);
/// Takes over `surface` whatever happens, and never waits: an error means the queue is full or the receiver gone.
kern_return_t surface_port_send(mach_port_t to, uint32_t page, uint32_t part, mach_port_t surface);
/// Takes one waiting picture. MACH_RCV_TIMED_OUT when there is none; KERN_INVALID_ARGUMENT for a
/// message that isn't one, which is thrown away.
kern_return_t surface_port_receive(mach_port_t on, SurfacePicture *picture);

#endif  // SURFACE_PORT_H_
