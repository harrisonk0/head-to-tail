#define _DARWIN_C_SOURCE
#include "RDPClient.h"
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include <freerdp/freerdp.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/input.h>
#include <freerdp/locale/keyboard.h>
#include <freerdp/transport_io.h>
#include <openssl/pem.h>
#include <openssl/x509.h>
#include <winpr/winsock.h>
#include <winpr/wlog.h>

typedef struct {
    uint16_t flags, x, y;
    uint32_t key;
    int type;
} Input;

struct H2TRDP {
    freerdp *engine;
    int fd, stop_fd, stopped, status;
    pthread_mutex_t lock;
    char trusted[65], fingerprint[65], message[256];
    uint8_t *pixels;
    uint32_t width, height;
    uint64_t frame;
    Input inputs[128];
    size_t count;
};

typedef struct {
    int fd;
    HANDLE event;
} SocketLayer;

static int layer_read(void *ref, void *data, int bytes) {
    SocketLayer *socket = ref;
    WSAResetEvent(socket->event);
    return (int)recv(socket->fd, data, (size_t)bytes, 0);
}

static int layer_write(void *ref, const void *data, int bytes) {
    return (int)send(((SocketLayer *)ref)->fd, data, (size_t)bytes, 0);
}

static BOOL layer_close(void *ref) {
    SocketLayer *socket = ref;
    if (socket->fd >= 0) {
        close(socket->fd);
        socket->fd = -1;
    }
    if (socket->event) {
        WSACloseEvent(socket->event);
        socket->event = NULL;
    }
    return TRUE;
}

static BOOL layer_wait(void *ref, BOOL write, DWORD timeout) {
    struct pollfd descriptor = { .fd = ((SocketLayer *)ref)->fd, .events = write ? POLLOUT : POLLIN };
    int result;
    do { result = poll(&descriptor, 1, (int)timeout); } while (result < 0 && errno == EINTR);
    return result > 0;
}

static HANDLE layer_event(void *ref) {
    return ((SocketLayer *)ref)->event;
}

static rdpTransportLayer *attach(rdpTransport *transport, const char *host, int port, DWORD timeout) {
    (void)host; (void)port; (void)timeout;
    H2TRDP *client = freerdp_get_io_callback_context(transport_get_context(transport));
    // One descriptor per session. Redirects and reconnects cannot dial a second host.
    int fd = client->fd;
    client->fd = -1;
    if (fd < 0) return NULL;
    rdpTransportLayer *layer = transport_layer_new(transport, sizeof(SocketLayer));
    if (!layer) {
        close(fd);
        return NULL;
    }
    SocketLayer *socket = layer->userContext;
    socket->fd = fd;
    socket->event = WSACreateEvent();
    layer->Read = layer_read;
    layer->Write = layer_write;
    layer->Close = layer_close;
    layer->Wait = layer_wait;
    layer->GetEvent = layer_event;
    if (!socket->event || WSAEventSelect((SOCKET)fd, socket->event, FD_READ | FD_CLOSE)) {
        transport_layer_free(layer);
        return NULL;
    }
    return layer;
}

static int verify_certificate(freerdp *engine, const BYTE *pem, size_t length,
                              const char *hostname, UINT16 port, DWORD flags) {
    (void)hostname; (void)port; (void)flags;
    H2TRDP *client = freerdp_get_io_callback_context(engine->context);
    if (length > 65536) return -1;
    BIO *input = BIO_new_mem_buf(pem, (int)length);
    if (!input) return -1;
    X509 *cert = PEM_read_bio_X509(input, NULL, NULL, NULL);
    BIO_free(input);
    if (!cert) return -1;
    unsigned char digest[32];
    unsigned int size = 0;
    int ok = X509_digest(cert, EVP_sha256(), digest, &size);
    X509_free(cert);
    if (!ok || size != sizeof(digest)) return -1;
    pthread_mutex_lock(&client->lock);
    for (size_t index = 0; index < sizeof(digest); index++)
        snprintf(client->fingerprint + 2 * index, 3, "%02x", digest[index]);
    ok = strcmp(client->fingerprint, client->trusted) == 0;
    pthread_mutex_unlock(&client->lock);
    // Reject before password authentication unless the selected endpoint is pinned.
    return ok ? 1 : -1;
}

static BOOL publish_frame(rdpContext *context) {
    H2TRDP *client = freerdp_get_io_callback_context(context);
    rdpGdi *gdi = context->gdi;
    if (!gdi || !gdi->primary_buffer || gdi->width <= 0 || gdi->height <= 0 ||
        gdi->width > 4096 || gdi->height > 2160 || gdi->stride < (uint32_t)gdi->width * 4)
        return FALSE;

    pthread_mutex_lock(&client->lock);
    uint32_t width = (uint32_t)gdi->width, height = (uint32_t)gdi->height;
    size_t row = (size_t)width * 4;
    if (!client->pixels || client->width != width || client->height != height) {
        uint8_t *pixels = realloc(client->pixels, row * height);
        if (!pixels) {
            pthread_mutex_unlock(&client->lock);
            return FALSE;
        }
        client->pixels = pixels;
        client->width = width;
        client->height = height;
    }
    for (uint32_t y = 0; y < height; y++)
        memcpy(client->pixels + y * row, gdi->primary_buffer + y * gdi->stride, row);
    client->frame++;
    pthread_mutex_unlock(&client->lock);
    return TRUE;
}

static BOOL connected(freerdp *engine) {
    if (!gdi_init(engine, PIXEL_FORMAT_BGRX32)) return FALSE;
    engine->context->update->EndPaint = publish_frame;
    return publish_frame(engine->context);
}

H2TRDP *h2t_rdp_create(int fd, const char *host, uint16_t port, const char *username,
                       const char *password, const char *domain, const char *pin) {
    H2TRDP *client = calloc(1, sizeof(*client));
    if (!client) { close(fd); return NULL; }
    client->fd = fd;
    client->stop_fd = dup(fd);
    if (pthread_mutex_init(&client->lock, NULL)) {
        close(fd);
        if (client->stop_fd >= 0) close(client->stop_fd);
        free(client);
        return NULL;
    }
    int no_sigpipe = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &no_sigpipe, sizeof(no_sigpipe));
    snprintf(client->trusted, sizeof(client->trusted), "%s", pin);
    // FreeRDP's external verification error can print the peer certificate.
    WLog_SetLogLevel(WLog_Get("com.freerdp.crypto"), WLOG_OFF);
    client->engine = freerdp_new();
    if (client->stop_fd < 0 || !client->engine || !freerdp_context_new(client->engine))
        goto fail;

    freerdp *engine = client->engine;
    engine->VerifyX509Certificate = verify_certificate;
    engine->PostConnect = connected;
    rdpTransportIo transport = *freerdp_get_io_callbacks(engine->context);
    transport.ConnectLayer = attach;
    if (!freerdp_set_io_callback_context(engine->context, client) ||
        !freerdp_set_io_callbacks(engine->context, &transport))
        goto fail;
    rdpSettings *s = engine->context->settings;
    if (!freerdp_settings_set_string(s, FreeRDP_ServerHostname, host) ||
        !freerdp_settings_set_uint32(s, FreeRDP_ServerPort, port) ||
        !freerdp_settings_set_string(s, FreeRDP_Username, username) ||
        !freerdp_settings_set_string(s, FreeRDP_Password, password) ||
        !freerdp_settings_set_string(s, FreeRDP_Domain, domain) ||
        !freerdp_settings_set_bool(s, FreeRDP_ExternalCertificateManagement, TRUE) ||
        !freerdp_settings_set_bool(s, FreeRDP_NlaSecurity, TRUE) ||
        !freerdp_settings_set_bool(s, FreeRDP_TlsSecurity, TRUE) ||
        !freerdp_settings_set_bool(s, FreeRDP_RdpSecurity, FALSE) ||
        !freerdp_settings_set_bool(s, FreeRDP_AutoReconnectionEnabled, FALSE) ||
        !freerdp_settings_set_bool(s, FreeRDP_SupportGraphicsPipeline, FALSE) ||
        !freerdp_settings_set_bool(s, FreeRDP_NSCodec, TRUE) ||
        !freerdp_settings_set_bool(s, FreeRDP_UnicodeInput, TRUE) ||
        !freerdp_settings_set_uint32(s, FreeRDP_DesktopWidth, 1280) ||
        !freerdp_settings_set_uint32(s, FreeRDP_DesktopHeight, 720))
        goto fail;
    return client;
fail:
    h2t_rdp_destroy(client);
    return NULL;
}

static void flush_inputs(H2TRDP *client) {
    Input events[128];
    pthread_mutex_lock(&client->lock);
    size_t count = client->count;
    memcpy(events, client->inputs, count * sizeof(Input));
    client->count = 0;
    pthread_mutex_unlock(&client->lock);
    rdpInput *input = client->engine->context->input;
    for (size_t index = 0; index < count; index++) {
        Input event = events[index];
        if (event.type == 0) {
            freerdp_input_send_mouse_event(input, event.flags, event.x, event.y);
        } else if (event.type == 1) {
            freerdp_input_send_unicode_keyboard_event(input, 0, event.key);
            freerdp_input_send_unicode_keyboard_event(input, KBD_FLAGS_RELEASE, event.key);
        } else if (event.type >= 3) {
            uint32_t scan = GetVirtualScanCodeFromVirtualKeyCode(event.key, 4);
            if (scan) {
                freerdp_input_send_keyboard_event_ex(input, event.type != 4, FALSE, scan);
                if (event.type == 5)
                    freerdp_input_send_keyboard_event_ex(input, FALSE, FALSE, scan);
            }
        } else {
            freerdp_input_send_keyboard_event_ex(input, TRUE, FALSE, event.key);
            freerdp_input_send_keyboard_event_ex(input, FALSE, FALSE, event.key);
        }
    }
}

void h2t_rdp_run(H2TRDP *client) {
    freerdp *engine = client->engine;
    if (freerdp_connect(engine)) {
        pthread_mutex_lock(&client->lock);
        client->status = 1;
        pthread_mutex_unlock(&client->lock);
        for (;;) {
            pthread_mutex_lock(&client->lock);
            int stopped = client->stopped;
            pthread_mutex_unlock(&client->lock);
            if (stopped || freerdp_shall_disconnect_context(engine->context)) break;
            flush_inputs(client);
            HANDLE handles[64];
            DWORD count = freerdp_get_event_handles(engine->context, handles, 64);
            if (count == 0) break;
            DWORD ready = WaitForMultipleObjects(count, handles, FALSE, 20);
            if (ready == WAIT_FAILED ||
                (ready != WAIT_TIMEOUT && !freerdp_check_event_handles(engine->context)))
                break;
        }
    }
    UINT32 error = freerdp_get_last_error(engine->context);
    freerdp_disconnect(engine);
    if (engine->context->gdi) gdi_free(engine);
    pthread_mutex_lock(&client->lock);
    if (!client->stopped && client->fingerprint[0] && strcmp(client->fingerprint, client->trusted)) {
        client->status = client->trusted[0] ? -1 : 2;
        snprintf(client->message, sizeof(client->message), "%s",
            client->trusted[0] ? "The saved RDP certificate changed." : "Verify the Windows certificate.");
    } else {
        client->status = -1;
        const char *message = error ? freerdp_get_last_error_string(error) : NULL;
        snprintf(client->message, sizeof(client->message), "%s", message ? message : "Remote desktop disconnected.");
    }
    shutdown(client->stop_fd, SHUT_RDWR);
    pthread_mutex_unlock(&client->lock);
}

void h2t_rdp_stop(H2TRDP *client) {
    pthread_mutex_lock(&client->lock);
    client->stopped = 1;
    if (client->stop_fd >= 0) shutdown(client->stop_fd, SHUT_RDWR);
    pthread_mutex_unlock(&client->lock);
}

void h2t_rdp_destroy(H2TRDP *client) {
    if (client->engine) {
        if (client->engine->context) freerdp_context_free(client->engine);
        freerdp_free(client->engine);
    }
    if (client->fd >= 0) close(client->fd);
    if (client->stop_fd >= 0) close(client->stop_fd);
    free(client->pixels);
    pthread_mutex_destroy(&client->lock);
    free(client);
}

int h2t_rdp_status(H2TRDP *client, char *message, size_t length, char *fingerprint, size_t capacity) {
    pthread_mutex_lock(&client->lock);
    int result = client->status;
    snprintf(message, length, "%s", client->message);
    snprintf(fingerprint, capacity, "%s", client->fingerprint);
    pthread_mutex_unlock(&client->lock);
    return result;
}

uint8_t *h2t_rdp_frame(H2TRDP *client, uint32_t *width, uint32_t *height, uint64_t *generation) {
    pthread_mutex_lock(&client->lock);
    uint8_t *copy = NULL;
    if (client->pixels && *generation != client->frame) {
        size_t size = (size_t)client->width * client->height * 4;
        copy = malloc(size);
        if (copy) {
            memcpy(copy, client->pixels, size);
            *width = client->width;
            *height = client->height;
            *generation = client->frame;
        }
    }
    pthread_mutex_unlock(&client->lock);
    return copy;
}

static void enqueue(H2TRDP *client, Input input) {
    pthread_mutex_lock(&client->lock);
    if (client->count < 128)
        client->inputs[client->count++] = input;
    pthread_mutex_unlock(&client->lock);
}

void h2t_rdp_mouse(H2TRDP *client, uint16_t flags, uint16_t x, uint16_t y) {
    enqueue(client, (Input){ .flags = flags, .x = x, .y = y });
}

void h2t_rdp_key(H2TRDP *client, uint16_t scancode) {
    enqueue(client, (Input){ .key = scancode, .type = 2 });
}

size_t h2t_rdp_text(H2TRDP *client, const uint16_t *units, size_t count) {
    pthread_mutex_lock(&client->lock);
    size_t free_slots = sizeof(client->inputs) / sizeof(client->inputs[0]) - client->count;
    size_t copied = count < free_slots ? count : free_slots;
    if (copied > 0 && units[copied - 1] >= 0xD800 && units[copied - 1] <= 0xDBFF)
        copied--; // Keep both halves of a supplementary Unicode character together.
    for (size_t index = 0; index < copied; index++)
        client->inputs[client->count++] = (Input){ .key = units[index], .type = 1 };
    pthread_mutex_unlock(&client->lock);
    return copied;
}

void h2t_rdp_virtual_key(H2TRDP *client, uint32_t code, int released) {
    enqueue(client, (Input){ .key = code, .type = released < 0 ? 5 : (released ? 4 : 3) });
}
