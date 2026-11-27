//go:build h2tlite

package main

// #include <stdlib.h>
import "C"

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	neturl "net/url"
	"os"
	"path"
	"strconv"
	"strings"
	"sync"
	"time"
	"unsafe"

	"github.com/coder/websocket"
	"github.com/hirochachacha/go-smb2"
	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"
	"golang.org/x/net/dns/dnsmessage"
	"golang.org/x/sys/unix"
	"tailscale.com/client/local"
	"tailscale.com/ipn"
	"tailscale.com/net/socks5"
	"tailscale.com/tailcfg"
)

type liteRequest struct {
	Action, Address, Username, Password, Key, Passphrase, Fingerprint string
	Protocol, Share, Domain, Path, Local, ExitID                      string
	ID                                                                uint64
	Width, Height                                                     int
}

type liteFile struct {
	Name      string
	Directory bool
	Size      int64
}

type liteReply struct {
	Error, Fingerprint, Password, Output string
	Port                                 uint16
	ID                                   uint64
	Ended                                bool
	Files                                []liteFile
}

var liteProxy struct {
	sync.Mutex
	listener *liteListener
}

var liteSessions = struct {
	sync.Mutex
	next  uint64
	items map[uint64]*liteSession
}{items: make(map[uint64]*liteSession)}

//export H2TLiteStart
func H2TLiteStart(control, hostname, stateDir *C.char) C.int {
	return startEngine(control, hostname, stateDir, nil, true)
}

//export H2TLiteStatus
func H2TLiteStatus() *C.char {
	r := activeRuntime()
	if r == nil || r.liteStarted == nil {
		return H2TStatusJSON()
	}
	select {
	case <-r.liteStarted:
	default:
		return H2TStatusJSON()
	}
	r.mu.RLock()
	status := h2tStatus{State: r.state, Error: r.lastError, IPs: r.ips, AuthURL: r.authURL}
	r.mu.RUnlock()
	if status.State != "error" && r.ctx.Err() == nil {
		ctx, cancel := context.WithTimeout(r.ctx, 2*time.Second)
		defer cancel()
		if client, err := r.server.LocalClient(); err == nil {
			if state, err := client.StatusWithoutPeers(ctx); err == nil {
				status.State = "starting"
				status.AuthURL = liteRegistrationURL(state.AuthURL)
				status.IPs = nil
				if state.BackendState == "Running" {
					status.State = "connected"
					status.AuthURL = ""
					for _, address := range state.TailscaleIPs {
						status.IPs = append(status.IPs, address.String())
					}
				}
			}
		}
	}
	data, _ := json.Marshal(status)
	return C.CString(string(data))
}

// Take the registration link directly from the connected control client, not
// from its logs. An alias can return a different canonical HTTPS hostname.
func liteRegistrationURL(raw string) string {
	url, err := neturl.Parse(raw)
	if err != nil || url.Scheme != "https" || url.Hostname() == "" || url.User != nil ||
		url.Fragment != "" || !strings.HasPrefix(url.Path, "/register/") ||
		strings.TrimPrefix(url.Path, "/register/") == "" {
		return ""
	}
	return url.String()
}

//export H2TLiteStop
func H2TLiteStop() {
	if r := activeRuntime(); r != nil {
		r.cancel()
	}
	stopLiteDesktop(0, "")
	closeLiteProxy()
	liteSessions.Lock()
	for id, session := range liteSessions.items {
		session.conn.Close()
		delete(liteSessions.items, id)
	}
	liteSessions.Unlock()
	H2TStop()
}

//export H2TLiteCommand
func H2TLiteCommand(raw *C.char) *C.char {
	var req liteRequest
	var reply liteReply
	if raw == nil || json.Unmarshal([]byte(C.GoString(raw)), &req) != nil {
		reply.Error = "Invalid request"
	} else if err := handleLite(req, &reply); err != nil {
		reply.Error = err.Error()
	}
	data, _ := json.Marshal(reply)
	return C.CString(string(data))
}

func handleLite(req liteRequest, reply *liteReply) error {
	switch req.Action {
	case "stopVNC":
		stopLiteDesktop(req.ID, req.Password)
		return nil
	case "stopBrowser":
		liteProxy.Lock()
		if l := liteProxy.listener; l != nil && uint64(l.Addr().(*net.TCPAddr).Port) == req.ID && l.password == req.Password {
			l.Close()
			liteProxy.listener = nil
		}
		liteProxy.Unlock()
		return nil
	case "sshRead", "sshClose", "sshResize":
		return liteSessionAction(req, reply)
	}
	r := activeRuntime()
	if r == nil || r.bridge != nil {
		return errors.New("Connect to Headscale first")
	}
	ctx, cancel := context.WithTimeout(r.ctx, 30*time.Second)
	defer cancel()
	switch req.Action {
	case "rdp":
		return openLiteRDP(ctx, r, req.Address, reply)
	case "vnc":
		return startLiteDesktop(r, req, reply)
	case "browser":
		return startLiteProxy(ctx, r, req.ExitID, reply)
	case "ssh":
		conn, client, err := liteSSH(ctx, r, req, reply)
		if err != nil {
			return err
		}
		return startLiteShell(r, conn, client, reply)
	case "list", "download", "upload":
		return liteFiles(ctx, r, req, reply)
	}
	return errors.New("Unknown operation")
}

func liteDial(ctx context.Context, r *h2tRuntime, address string, viaExit string) (net.Conn, error) {
	lc, err := r.server.LocalClient()
	if err != nil {
		return nil, err
	}
	st, err := lc.Status(ctx)
	if err != nil || st.BackendState != "Running" {
		return nil, errors.New("Headscale connection unavailable")
	}
	if viaExit != "" && (st.ExitNodeStatus == nil || string(st.ExitNodeStatus.ID) != viaExit || !st.ExitNodeStatus.Online) {
		return nil, errors.New("Selected exit node unavailable")
	}
	dialer := r.server.Sys().Dialer.Get()
	dest, err := liteResolve(ctx, lc, address)
	if err != nil {
		return nil, err
	}
	if dialer.UseNetstackForIP == nil || !dialer.UseNetstackForIP(dest.Addr()) || dialer.NetstackDialTCP == nil {
		return nil, errors.New("No tailnet route to this destination")
	}
	if viaExit == "" {
		// A browser exit must not make File or SSH credentials routable to
		// arbitrary internet servers. Allow peers and approved subnet routes.
		addr := dest.Addr()
		private := false
		for _, peer := range st.Peer {
			if peer == nil {
				continue
			}
			for _, ip := range peer.TailscaleIPs {
				private = private || addr == ip
			}
			if routes := peer.PrimaryRoutes; routes != nil {
				for _, prefix := range routes.All() {
					private = private || (prefix.Bits() > 0 && prefix.Contains(addr))
				}
			}
		}
		if !private {
			return nil, errors.New("Destination is outside the tailnet. Choose Direct or an exit node for public browsing.")
		}
	}
	// Force netstack. UserDial can otherwise select the system dialer if
	// the route disappears between resolution and connection.
	return dialer.NetstackDialTCP(ctx, dest)
}

// Use the engine's resolver and pass a numeric address onward. Passing the host
// to the standard dialer could resolve it on the device outside the tailnet.
func liteResolve(ctx context.Context, lc *local.Client, address string) (netip.AddrPort, error) {
	host, textPort, err := net.SplitHostPort(address)
	if err != nil {
		return netip.AddrPort{}, errors.New("Invalid destination")
	}
	port, err := strconv.ParseUint(textPort, 10, 16)
	if err != nil || port == 0 {
		return netip.AddrPort{}, errors.New("Invalid port")
	}
	parsed, err := netip.ParseAddr(host)
	if err == nil {
		return netip.AddrPortFrom(parsed.Unmap(), uint16(port)), nil
	}
	for _, kind := range []string{"A", "AAAA"} {
		raw, _, err := lc.QueryDNS(ctx, host, kind)
		if err != nil {
			continue
		}
		var dns dnsmessage.Message
		if dns.Unpack(raw) != nil || dns.RCode != dnsmessage.RCodeSuccess {
			continue
		}
		for _, resource := range dns.Answers {
			switch record := resource.Body.(type) {
			case *dnsmessage.AResource:
				return netip.AddrPortFrom(netip.AddrFrom4(record.A), uint16(port)), nil
			case *dnsmessage.AAAAResource:
				return netip.AddrPortFrom(netip.AddrFrom16(record.AAAA).Unmap(), uint16(port)), nil
			}
		}
	}
	return netip.AddrPort{}, errors.New("Destination could not be resolved by the tailnet")
}

type liteListener struct {
	net.Listener
	mu       sync.Mutex
	closed   bool
	clients  map[*liteProxyConn]struct{}
	password string
}

type liteProxyConn struct {
	net.Conn
	owner *liteListener
}

func (l *liteListener) Accept() (net.Conn, error) {
	c, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed {
		c.Close()
		return nil, net.ErrClosed
	}
	client := &liteProxyConn{Conn: c, owner: l}
	l.clients[client] = struct{}{}
	return client, nil
}

func (c *liteProxyConn) Close() error {
	c.owner.mu.Lock()
	delete(c.owner.clients, c)
	c.owner.mu.Unlock()
	return c.Conn.Close()
}

func (l *liteListener) Close() error {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.closed = true
	for client := range l.clients {
		client.Conn.Close()
	}
	return l.Listener.Close()
}

func closeLiteProxy() {
	liteProxy.Lock()
	defer liteProxy.Unlock()
	if liteProxy.listener != nil {
		liteProxy.listener.Close()
		liteProxy.listener = nil
	}
}

func startLiteProxy(ctx context.Context, r *h2tRuntime, exitID string, reply *liteReply) error {
	liteProxy.Lock()
	defer liteProxy.Unlock()
	if liteProxy.listener != nil {
		liteProxy.listener.Close()
		liteProxy.listener = nil
	}
	lc, err := r.server.LocalClient()
	if err != nil {
		return err
	}
	if exitID != "" {
		st, err := lc.Status(ctx)
		if err != nil {
			return err
		}
		found := false
		for _, peer := range st.Peer {
			found = found || (peer != nil && string(peer.ID) == exitID && peer.ExitNodeOption && peer.Online)
		}
		if !found {
			return errors.New("Choose an online exit node")
		}
	}
	_, err = lc.EditPrefs(ctx, &ipn.MaskedPrefs{Prefs: ipn.Prefs{ExitNodeID: tailcfg.StableNodeID(exitID), RouteAll: true},
		ExitNodeIDSet: true, ExitNodeIPSet: true, AutoExitNodeSet: true, RouteAllSet: true})
	if err != nil {
		return err
	}
	var secret [24]byte
	if _, err = rand.Read(secret[:]); err != nil {
		return err
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return err
	}
	if r.ctx.Err() != nil {
		ln.Close()
		return errors.New("Headscale disconnected")
	}
	listener := &liteListener{Listener: ln, clients: make(map[*liteProxyConn]struct{}), password: hex.EncodeToString(secret[:])}
	liteProxy.listener = listener
	reply.Port = uint16(ln.Addr().(*net.TCPAddr).Port)
	reply.Password = listener.password
	srv := &socks5.Server{Username: "headtotail", Password: reply.Password, Logf: func(string, ...any) {},
		Dialer: func(ctx context.Context, network, addr string) (net.Conn, error) {
			if network != "tcp" {
				return nil, errors.New("Only TCP is supported")
			}
			ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
			defer cancel()
			return liteDial(ctx, r, addr, exitID)
		}}
	go srv.Serve(listener)
	return nil
}

// Return one end of an unnamed, private socket pair to the native RDP engine.
// The other end is bridged only to the selected peer over the userspace tailnet.
func openLiteRDP(ctx context.Context, r *h2tRuntime, address string, reply *liteReply) error {
	remote, err := liteDial(ctx, r, address, "")
	if err != nil {
		return err
	}
	fds, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_STREAM, 0)
	if err != nil {
		remote.Close()
		return err
	}
	unix.CloseOnExec(fds[0])
	unix.CloseOnExec(fds[1])
	file := os.NewFile(uintptr(fds[0]), "lite-rdp")
	pipe, err := net.FileConn(file)
	file.Close()
	if err != nil {
		unix.Close(fds[1])
		remote.Close()
		return err
	}
	stop := context.AfterFunc(r.ctx, func() { pipe.Close(); remote.Close() })
	go func() {
		defer stop()
		defer pipe.Close()
		defer remote.Close()
		go func() { _, _ = io.Copy(remote, pipe); remote.Close() }()
		_, _ = io.Copy(pipe, remote)
	}()
	reply.ID = uint64(fds[1])
	return nil
}

func liteSSH(ctx context.Context, r *h2tRuntime, req liteRequest, reply *liteReply) (net.Conn, *ssh.Client, error) {
	cfg := &ssh.ClientConfig{User: req.Username, HostKeyCallback: func(_ string, _ net.Addr, key ssh.PublicKey) error {
		actual := ssh.FingerprintSHA256(key)
		if req.Fingerprint != actual {
			reply.Fingerprint = actual
			if req.Fingerprint != "" {
				return errors.New("SSH host key changed")
			}
			return errors.New("SSH host key requires confirmation")
		}
		return nil
	}}
	switch req.Protocol {
	case "tailssh":
		// Tailscale SSH authenticates the originating tailnet identity.
	case "key":
		var signer ssh.Signer
		var err error
		if req.Passphrase == "" {
			signer, err = ssh.ParsePrivateKey([]byte(req.Key))
		} else {
			signer, err = ssh.ParsePrivateKeyWithPassphrase([]byte(req.Key), []byte(req.Passphrase))
		}
		if err != nil {
			return nil, nil, err
		}
		cfg.Auth = []ssh.AuthMethod{ssh.PublicKeys(signer)}
	case "password":
		cfg.Auth = []ssh.AuthMethod{ssh.Password(req.Password)}
	default:
		return nil, nil, errors.New("Choose an SSH authentication method")
	}
	conn, err := liteDial(ctx, r, req.Address, "")
	if err != nil {
		return nil, nil, err
	}
	deadline, _ := ctx.Deadline()
	conn.SetDeadline(deadline)
	sshConn, channels, requests, err := ssh.NewClientConn(conn, req.Address, cfg)
	if err != nil {
		conn.Close()
		return nil, nil, err
	}
	return conn, ssh.NewClient(sshConn, channels, requests), nil
}

type liteSession struct {
	conn   net.Conn
	shell  *ssh.Session
	input  io.Writer
	mu     sync.Mutex
	buffer []byte
	ended  bool
}

func (s *liteSession) Write(data []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	const limit = 256 << 10
	if len(data) >= limit {
		s.buffer = append(s.buffer[:0], data[len(data)-limit:]...)
	} else {
		if drop := len(s.buffer) + len(data) - limit; drop > 0 {
			s.buffer = s.buffer[drop:]
		}
		s.buffer = append(s.buffer, data...)
	}
	return len(data), nil
}

func startLiteShell(r *h2tRuntime, conn net.Conn, client *ssh.Client, reply *liteReply) error {
	keep := false
	defer func() {
		if !keep {
			client.Close()
		}
	}()
	shell, err := client.NewSession()
	if err != nil {
		return err
	}
	input, err := shell.StdinPipe()
	if err != nil {
		return err
	}
	s := &liteSession{conn: conn, shell: shell, input: input}
	shell.Stdout, shell.Stderr = s, s
	if err = shell.RequestPty("xterm-256color", 24, 80, ssh.TerminalModes{}); err != nil {
		return err
	}
	if err = shell.Shell(); err != nil {
		return err
	}
	conn.SetDeadline(time.Time{})
	liteSessions.Lock()
	defer liteSessions.Unlock()
	if r.ctx.Err() != nil {
		return errors.New("Headscale disconnected")
	}
	liteSessions.next++
	reply.ID = liteSessions.next
	liteSessions.items[reply.ID] = s
	keep = true
	go func() {
		_ = shell.Wait()
		_ = client.Close()
		s.mu.Lock()
		s.ended = true
		s.mu.Unlock()
	}()
	return nil
}

func liteSessionAction(req liteRequest, reply *liteReply) error {
	liteSessions.Lock()
	s := liteSessions.items[req.ID]
	if req.Action == "sshClose" {
		delete(liteSessions.items, req.ID)
	}
	liteSessions.Unlock()
	if s == nil {
		reply.Ended = true
		return nil
	}
	switch req.Action {
	case "sshClose":
		return s.conn.Close()
	case "sshResize":
		if req.Width >= 10 && req.Width <= 500 && req.Height >= 3 && req.Height <= 300 {
			return s.shell.WindowChange(req.Height, req.Width)
		}
	case "sshRead":
		s.mu.Lock()
		reply.Output = base64.StdEncoding.EncodeToString(s.buffer)
		s.buffer = nil
		reply.Ended = s.ended
		s.mu.Unlock()
	}
	return nil
}

//export H2TLiteSSHInput
func H2TLiteSSHInput(id C.ulonglong, chars unsafe.Pointer, length C.int) {
	if chars == nil || length <= 0 || length > 65536 {
		return
	}
	liteSessions.Lock()
	s := liteSessions.items[uint64(id)]
	liteSessions.Unlock()
	if s == nil {
		return
	}
	s.conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	_, _ = s.input.Write(C.GoBytes(chars, length))
	s.conn.SetWriteDeadline(time.Time{})
}

func liteFiles(ctx context.Context, r *h2tRuntime, req liteRequest, reply *liteReply) error {
	var list func(string) ([]os.FileInfo, error)
	var open func(string) (io.ReadCloser, error)
	var create func(string) (io.WriteCloser, error)
	var remove func(string) error
	switch req.Protocol {
	case "smb":
		remote, err := liteDial(ctx, r, req.Address, "")
		if err != nil {
			return err
		}
		defer remote.Close()
		deadline, _ := ctx.Deadline()
		remote.SetDeadline(deadline)
		stop := context.AfterFunc(ctx, func() { remote.Close() })
		defer stop()
		d := &smb2.Dialer{Initiator: &smb2.NTLMInitiator{User: req.Username, Password: req.Password, Domain: req.Domain}}
		session, err := d.DialContext(ctx, remote)
		if err != nil {
			return err
		}
		defer session.Logoff()
		if req.Share == "" || strings.ContainsAny(req.Share, "/\\") {
			return errors.New("Enter a share name")
		}
		share, err := session.Mount(req.Share)
		if err != nil {
			return err
		}
		defer share.Umount()
		req.Path = strings.ReplaceAll(strings.TrimPrefix(path.Clean("/"+req.Path), "/"), "/", "\\")
		list, remove = share.ReadDir, share.Remove
		open = func(name string) (io.ReadCloser, error) { return share.Open(name) }
		create = func(name string) (io.WriteCloser, error) {
			return share.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		}
	default:
		conn, client, err := liteSSH(ctx, r, req, reply)
		if err != nil {
			return err
		}
		defer client.Close()
		stop := context.AfterFunc(ctx, func() { conn.Close() })
		defer stop()
		fs, err := sftp.NewClient(client)
		if err != nil {
			return err
		}
		defer fs.Close()
		list, remove = fs.ReadDir, fs.Remove
		open = func(name string) (io.ReadCloser, error) { return fs.Open(name) }
		create = func(name string) (io.WriteCloser, error) { return fs.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL) }
	}
	switch req.Action {
	case "list":
		entries, err := list(req.Path)
		if err != nil {
			return err
		}
		reply.Files = make([]liteFile, 0, len(entries))
		for _, entry := range entries {
			reply.Files = append(reply.Files, liteFile{entry.Name(), entry.IsDir(), entry.Size()})
		}
	case "download":
		src, err := open(req.Path)
		if err != nil {
			return err
		}
		defer src.Close()
		dst, err := os.OpenFile(req.Local, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		if err != nil {
			return err
		}
		if err = copyLiteFile(dst, src); err != nil {
			os.Remove(req.Local)
			return err
		}
	case "upload":
		src, err := os.Open(req.Local)
		if err != nil {
			return err
		}
		defer src.Close()
		dst, err := create(req.Path)
		if err != nil {
			return err
		}
		if err = copyLiteFile(dst, src); err != nil {
			if cleanupErr := remove(req.Path); cleanupErr != nil {
				return fmt.Errorf("%w (a partial remote file may remain)", err)
			}
			return err
		}
	}
	return nil
}

func copyLiteFile(dst io.WriteCloser, src io.Reader) error {
	_, writeErr := io.Copy(dst, src)
	closeErr := dst.Close()
	return errors.Join(writeErr, closeErr)
}

type liteDesktopServer struct {
	server *http.Server
	port   uint16
	secret string
	cancel context.CancelFunc
}

var liteDesktop struct {
	sync.Mutex
	current *liteDesktopServer
}

func stopLiteDesktop(port uint64, secret string) {
	liteDesktop.Lock()
	defer liteDesktop.Unlock()
	desktop := liteDesktop.current
	if desktop == nil || (port != 0 && (uint64(desktop.port) != port || desktop.secret != secret)) {
		return
	}
	desktop.cancel()
	desktop.server.Close()
	liteDesktop.current = nil
}

func startLiteDesktop(r *h2tRuntime, req liteRequest, reply *liteReply) error {
	files, err := os.OpenRoot(req.Local)
	if err != nil {
		return errors.New("VNC viewer resources are unavailable")
	}
	var token [32]byte
	if _, err = rand.Read(token[:]); err != nil {
		files.Close()
		return err
	}
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		files.Close()
		return err
	}
	ctx, cancel := context.WithCancel(r.ctx)
	secret := hex.EncodeToString(token[:])
	prefix := "/" + secret + "/"
	host := ln.Addr().String()
	origin := "http://" + host
	server := &http.Server{
		ReadHeaderTimeout: 3 * time.Second,
		IdleTimeout:       10 * time.Second,
		Handler: http.HandlerFunc(func(w http.ResponseWriter, request *http.Request) {
			if request.Host != host || request.Method != http.MethodGet || !strings.HasPrefix(request.URL.Path, prefix) {
				http.NotFound(w, request)
				return
			}
			switch name := strings.TrimPrefix(request.URL.Path, prefix); name {
			case "mandatory.json":
				w.Header().Set("Content-Type", "application/json")
				w.Header().Set("Cache-Control", "no-store")
				_ = json.NewEncoder(w).Encode(map[string]any{
					"host": "", "port": "", "path": "stream", "encrypt": false,
					"resize": "scale", "autoconnect": true,
				})
			case "stream":
				if request.Header.Get("Origin") != origin {
					http.Error(w, "Invalid origin", http.StatusForbidden)
					return
				}
				ws, err := websocket.Accept(w, request, &websocket.AcceptOptions{Subprotocols: []string{"binary"}})
				if err != nil {
					return
				}
				if ws.Subprotocol() != "binary" {
					ws.Close(websocket.StatusPolicyViolation, "Binary protocol required")
					return
				}
				link := websocket.NetConn(ctx, ws, websocket.MessageBinary)
				defer link.Close()
				connect, done := context.WithTimeout(ctx, 15*time.Second)
				remote, err := liteDial(connect, r, req.Address, "")
				done()
				if err != nil {
					return
				}
				defer remote.Close()
				stop := context.AfterFunc(ctx, func() { remote.Close() })
				defer stop()
				go func() { _, _ = io.Copy(remote, link); remote.Close() }()
				_, _ = io.Copy(link, remote)
			default:
				serveLiteVNCAsset(w, request, files, name, host)
			}
		}),
	}
	liteDesktop.Lock()
	defer liteDesktop.Unlock()
	if ctx.Err() != nil {
		ln.Close()
		files.Close()
		cancel()
		return errors.New("Headscale disconnected")
	}
	if old := liteDesktop.current; old != nil {
		old.cancel()
		old.server.Close()
	}
	desktop := &liteDesktopServer{server: server, port: uint16(ln.Addr().(*net.TCPAddr).Port), secret: secret, cancel: cancel}
	liteDesktop.current = desktop
	reply.Port, reply.Password = desktop.port, desktop.secret
	go func() { defer files.Close(); _ = server.Serve(ln) }()
	return nil
}

func serveLiteVNCAsset(w http.ResponseWriter, request *http.Request, files *os.Root, name, host string) {
	if name == "" || path.Clean(name) != name || strings.HasPrefix(name, "../") {
		http.NotFound(w, request)
		return
	}
	allowed := name == "vnc.html" || name == "startup.js" || name == "package.json" || name == "defaults.json" ||
		strings.HasPrefix(name, "app/") || strings.HasPrefix(name, "core/") || strings.HasPrefix(name, "vendor/")
	if !allowed {
		http.NotFound(w, request)
		return
	}
	file, err := files.Open(name)
	if err != nil {
		http.NotFound(w, request)
		return
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() {
		http.NotFound(w, request)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self'; media-src 'self'; connect-src 'self' ws://"+host+"; frame-ancestors 'none'; form-action 'none'")
	if strings.HasSuffix(name, ".js") {
		w.Header().Set("Content-Type", "text/javascript; charset=utf-8")
	}
	http.ServeContent(w, request, name, info.ModTime(), file)
}
