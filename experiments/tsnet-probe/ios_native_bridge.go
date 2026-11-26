package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	neturl "net/url"
	"os"
	"strings"
	"sync"
	"time"
	"unsafe"

	"headtotail.dev/stagea/internal/config"
	"headtotail.dev/stagea/internal/packetbridge"
	"tailscale.com/ipn"
	"tailscale.com/tsnet"
)

type h2tRuntime struct {
	mu        sync.RWMutex
	state     string
	lastError string
	ips       []string
	peers     int

	authURL     string
	server      *tsnet.Server
	bridge      *packetbridge.Bridge
	cancel      context.CancelFunc
	ctx         context.Context
	recoveryMu  sync.Mutex
	liteStarted chan struct{}
}

var (
	h2tMu sync.Mutex
	h2t   *h2tRuntime
)

type h2tStatus struct {
	State   string   `json:"state"`
	Error   string   `json:"error,omitempty"`
	IPs     []string `json:"ips,omitempty"`
	Peers   int      `json:"peers"`
	AuthURL string   `json:"authURL,omitempty"`
}

func (r *h2tRuntime) update(state, errText string, ips []string, peers int) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.state, r.lastError, r.ips, r.peers = state, errText, ips, peers
	if state == "connected" {
		r.authURL = ""
	}
}

//export H2TStartAsync
func H2TStartAsync(control, hostname, stateDir, authKey *C.char) C.int {
	return startEngine(control, hostname, stateDir, authKey, false)
}

func startEngine(control, hostname, stateDir, authKey *C.char, lite bool) C.int {
	if control == nil || hostname == nil || stateDir == nil {
		return -1
	}
	_ = os.Setenv("TS_NO_LOGS_NO_SUPPORT", "1")
	url, err := config.NormalizeControlURL(C.GoString(control))
	if err != nil || C.GoString(hostname) == "" || C.GoString(stateDir) == "" {
		return -2
	}
	dir := C.GoString(stateDir)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return -3
	}
	var bridge *packetbridge.Bridge
	if !lite {
		bridge, err = packetbridge.New("head-to-tail-ios", 1280, 256)
		if err != nil {
			return -4
		}
	}
	key := ""
	if authKey != nil {
		key = C.GoString(authKey)
	}
	server := &tsnet.Server{
		ControlURL: url,
		Hostname:   C.GoString(hostname),
		Dir:        dir,
		AuthKey:    key,
	}
	if bridge != nil {
		server.Tun = newTunAdapter(bridge)
	}
	ctx, cancel := context.WithCancel(context.Background())
	r := &h2tRuntime{state: "starting", server: server, bridge: bridge, cancel: cancel, ctx: ctx}
	if lite {
		r.liteStarted = make(chan struct{})
	}
	server.UserLogf = func(format string, args ...any) {
		r.captureLoginLine(fmt.Sprintf(format, args...), url)
	}

	h2tMu.Lock()
	if h2t != nil {
		h2tMu.Unlock()
		cancel()
		if bridge != nil {
			_ = bridge.Close()
		}
		return -5
	}
	h2t = r
	h2tMu.Unlock()

	go func() {
		if lite {
			startErr := server.Start()
			close(r.liteStarted)
			if err := startErr; err != nil {
				if ctx.Err() == nil {
					r.update("error", err.Error(), nil, 0)
				}
				return
			}
			client, err := server.LocalClient()
			if err == nil {
				_, err = client.EditPrefs(ctx, &ipn.MaskedPrefs{
					Prefs: ipn.Prefs{RouteAll: true}, RouteAllSet: true,
					ExitNodeIDSet: true, ExitNodeIPSet: true, AutoExitNodeSet: true,
				})
			}
			if err != nil {
				if ctx.Err() == nil {
					r.update("error", err.Error(), nil, 0)
				}
				return
			}
		}
		status, err := server.Up(ctx)
		if err != nil {
			if ctx.Err() == nil {
				r.update("error", err.Error(), nil, 0)
			}
			return
		}
		ips := make([]string, 0, len(status.TailscaleIPs))
		for _, ip := range status.TailscaleIPs {
			ips = append(ips, ip.String())
		}
		if ctx.Err() == nil {
			r.update("connected", "", ips, len(status.Peer))
		}
	}()
	return 0
}

//export H2TStatusJSON
func H2TStatusJSON() *C.char {
	h2tMu.Lock()
	r := h2t
	h2tMu.Unlock()
	status := h2tStatus{State: "idle"}
	if r != nil {
		r.mu.RLock()
		status = h2tStatus{State: r.state, Error: r.lastError, IPs: append([]string(nil), r.ips...), Peers: r.peers, AuthURL: r.authURL}
		r.mu.RUnlock()
	}
	b, _ := json.Marshal(status)
	return C.CString(string(b))
}

//export H2TFreeCString
func H2TFreeCString(str *C.char) {
	C.free(unsafe.Pointer(str))
}

//export H2TInjectPacket
func H2TInjectPacket(data unsafe.Pointer, length C.int) C.int {
	if data == nil || length < 20 || length > 9000 {
		return -1
	}
	h2tMu.Lock()
	r := h2t
	h2tMu.Unlock()
	if r == nil || r.bridge == nil {
		return -2
	}
	if err := r.bridge.InjectFromOS(C.GoBytes(data, length)); err != nil {
		return -3
	}
	return 0
}

//export H2TReadPacket
func H2TReadPacket(destination unsafe.Pointer, capacity, timeoutMS C.int) C.int {
	if destination == nil || capacity <= 0 || capacity > 9000 || timeoutMS < 1 || timeoutMS > 5000 {
		return -1
	}
	h2tMu.Lock()
	r := h2t
	h2tMu.Unlock()
	if r == nil || r.bridge == nil {
		return -2
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(timeoutMS)*time.Millisecond)
	defer cancel()
	data, err := r.bridge.NextToOS(ctx)
	if errors.Is(err, context.DeadlineExceeded) {
		return 0
	}
	if err != nil {
		return -3
	}
	if len(data) > int(capacity) {
		return -4
	}
	copy(unsafe.Slice((*byte)(destination), int(capacity)), data)
	return C.int(len(data))
}

//export H2TStop
func H2TStop() {
	h2tMu.Lock()
	r := h2t
	h2t = nil
	h2tMu.Unlock()
	if r == nil {
		return
	}
	r.cancel()
	if r.bridge != nil {
		_ = r.bridge.Close()
	}
	if r.liteStarted != nil {
		<-r.liteStarted
	}
	_ = r.server.Close()
}

// captureLoginLine recognises only a Headscale registration URL at the
// configured control server. The auth URL is ephemeral and never logged here.
func (r *h2tRuntime) captureLoginLine(line, control string) {
	base, err := neturl.Parse(control)
	if err != nil {
		return
	}
	for _, field := range strings.Fields(line) {
		candidate := strings.Trim(field, " \t\r\n\"'<>(),")
		u, err := neturl.Parse(candidate)
		if err != nil || u.Scheme != "https" || u.Host != base.Host || !strings.HasPrefix(u.Path, "/register/") {
			continue
		}
		r.mu.Lock()
		r.authURL = u.String()
		r.mu.Unlock()
		return
	}
}
