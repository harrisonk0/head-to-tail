#pragma once
#include <stdint.h>
#include <stddef.h>

typedef struct H2TRDP H2TRDP;

// Takes ownership of the connected transport descriptor.
H2TRDP *h2t_rdp_create(int fd, const char *host, uint16_t port,
                       const char *username, const char *password,
                       const char *domain, const char *trusted_fingerprint);
void h2t_rdp_run(H2TRDP *client);
void h2t_rdp_stop(H2TRDP *client);
void h2t_rdp_destroy(H2TRDP *client);
int h2t_rdp_status(H2TRDP *client, char *message, size_t length, char *fingerprint, size_t capacity);
uint8_t *h2t_rdp_frame(H2TRDP *client, uint32_t *width, uint32_t *height, uint64_t *generation);
void h2t_rdp_mouse(H2TRDP *client, uint16_t flags, uint16_t x, uint16_t y);
void h2t_rdp_key(H2TRDP *client, uint16_t scancode);
size_t h2t_rdp_text(H2TRDP *client, const uint16_t *units, size_t count);
void h2t_rdp_virtual_key(H2TRDP *client, uint32_t code, int released);
