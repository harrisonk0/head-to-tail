//go:build h2tlite

package main

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"github.com/coder/websocket"
	"github.com/pkg/sftp"
	"golang.org/x/crypto/ssh"
	"golang.org/x/net/proxy"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"tailscale.com/ipn"
	"tailscale.com/net/netns"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
	"tailscale.com/tstest/integration"
	"tailscale.com/tstest/integration/testcontrol"
	"tailscale.com/types/logger"
)

func TestLiteRegistrationURL(t *testing.T) {
	const valid = "https://canonical.example.test/register/example"
	if got := liteRegistrationURL(valid); got != valid {
		t.Fatalf("canonical HTTPS registration URL rejected: %q", got)
	}
	for _, input := range []string{
		"http://example.test/register/example",
		"https://user@example.test/register/example",
		"https://example.test/register/",
		"https://example.test/register/example#fragment",
		"https://example.test/unrelated/example",
	} {
		if got := liteRegistrationURL(input); got != "" {
			t.Errorf("invalid registration URL accepted: %q", input)
		}
	}
}

func TestLiteRoutes(t *testing.T) {
	t.Setenv("TS_NO_LOGS_NO_SUPPORT", "1")
	netns.SetEnabled(false)
	defer netns.SetEnabled(true)
	control := &testcontrol.Server{
		DERPMap:        integration.RunDERPAndSTUN(t, logger.Discard, "127.0.0.1"),
		DNSConfig:      &tailcfg.DNSConfig{Proxied: true},
		MagicDNSDomain: "lite.test",
		AllOnline:      true,
	}
	control.HTTPTestServer = httptest.NewServer(control)
	defer control.HTTPTestServer.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()
	peer := &tsnet.Server{Dir: t.TempDir(), Hostname: "service", ControlURL: control.HTTPTestServer.URL, Ephemeral: true}
	defer peer.Close()
	status, err := peer.Up(ctx)
	if err != nil {
		t.Fatal(err)
	}
	lc, err := peer.LocalClient()
	if err != nil {
		t.Fatal(err)
	}
	routes := []netip.Prefix{netip.MustParsePrefix("0.0.0.0/0"), netip.MustParsePrefix("::/0")}
	_, err = lc.EditPrefs(ctx, &ipn.MaskedPrefs{Prefs: ipn.Prefs{AdvertiseRoutes: routes}, AdvertiseRoutesSet: true})
	if err != nil {
		t.Fatal(err)
	}
	control.SetSubnetRoutes(status.Self.PublicKey, routes)
	external := netip.MustParseAddrPort("203.0.113.42:8080")
	peer.RegisterFallbackTCPHandler(func(_, dst netip.AddrPort) (func(net.Conn), bool) {
		if dst != external {
			return nil, false
		}
		return echoLiteConn, true
	})
	ln, err := peer.Listen("tcp", ":8080")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go echoLiteConn(c)
		}
	}()
	client := &tsnet.Server{Dir: t.TempDir(), Hostname: "lite", ControlURL: control.HTTPTestServer.URL, Ephemeral: true}
	defer client.Close()
	if _, err = client.Up(ctx); err != nil {
		t.Fatal(err)
	}
	clientAPI, err := client.LocalClient()
	if err != nil {
		t.Fatal(err)
	}
	dnsName := status.Self.DNSName
	peerAddr := net.JoinHostPort(dnsName, "8080")
	runtime := &h2tRuntime{server: client, ctx: ctx}
	// A fallback to the native system dialer fails the test.
	client.Sys().Dialer.Get().SetSystemDialerForTest(func(context.Context, string, string) (net.Conn, error) {
		t.Error("Lite attempted a system dial")
		return nil, io.ErrClosedPipe
	})
	waitLite(t, ctx, func() (bool, error) {
		st, err := clientAPI.Status(ctx)
		if err != nil {
			return false, err
		}
		p := st.Peer[status.Self.PublicKey]
		return p != nil && p.Online && p.ExitNodeOption, nil
	})
	if conn, err := liteDial(ctx, runtime, external.String(), ""); err == nil {
		conn.Close()
		t.Fatal("public address was allowed on a tailnet-only route")
	}
	assertLiteEcho(t, ctx, runtime, peerAddr, "")
	testLitePrivateHTTP(t, ctx, runtime, peer, dnsName)
	exit := string(control.Node(status.Self.PublicKey).StableID)
	var setup liteReply
	if err = startLiteProxy(ctx, runtime, exit, &setup); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(closeLiteProxy)
	waitLite(t, ctx, func() (bool, error) {
		st, err := clientAPI.Status(ctx)
		if err != nil {
			return false, err
		}
		return st.ExitNodeStatus != nil && st.ExitNodeStatus.Online &&
			client.Sys().Dialer.Get().UseNetstackForIP(external.Addr()), nil
	})
	assertLiteEcho(t, ctx, runtime, external.String(), exit)
	dial, err := proxy.SOCKS5("tcp", net.JoinHostPort("127.0.0.1", itoaLitePort(setup.Port)),
		&proxy.Auth{User: "headtotail", Password: setup.Password}, proxy.Direct)
	if err != nil {
		t.Fatal(err)
	}
	conn, err := dial.(proxy.ContextDialer).DialContext(ctx, "tcp", external.String())
	if err != nil {
		t.Fatal(err)
	}
	checkLiteEcho(t, ctx, conn)
	var rdp liteReply
	if err := openLiteRDP(ctx, runtime, peerAddr, &rdp); err != nil {
		t.Fatal(err)
	}
	socket := os.NewFile(uintptr(rdp.ID), "rdp-check")
	conn, err = net.FileConn(socket)
	socket.Close()
	if err != nil {
		t.Fatal(err)
	}
	checkLiteEcho(t, ctx, conn)
	testLiteDesktop(t, ctx, runtime, peerAddr)
	testLiteSFTP(t, ctx, runtime, peer, dnsName)
	if conn, err := liteDial(ctx, runtime, external.String(), ""); err == nil {
		conn.Close()
		t.Fatal("a browser exit incorrectly opened public routing for private tools")
	}
	if conn, err := liteDial(ctx, runtime, external.String(), "different"); err == nil {
		conn.Close()
		t.Fatal("unavailable exit unexpectedly connected")
	}
}

func echoLiteConn(conn net.Conn) {
	defer conn.Close()
	_, _ = io.Copy(conn, conn)
}

func waitLite(t *testing.T, ctx context.Context, check func() (bool, error)) {
	t.Helper()
	for {
		yes, err := check()
		if err != nil {
			t.Fatal(err)
		}
		if yes {
			return
		}
		select {
		case <-ctx.Done():
			t.Fatal(ctx.Err())
		case <-time.After(100 * time.Millisecond):
		}
	}
}

func assertLiteEcho(t *testing.T, ctx context.Context, r *h2tRuntime, address, exit string) {
	t.Helper()
	conn, err := liteDial(ctx, r, address, exit)
	if err != nil {
		t.Fatal(err)
	}
	checkLiteEcho(t, ctx, conn)
}

func checkLiteEcho(t *testing.T, ctx context.Context, conn net.Conn) {
	t.Helper()
	defer conn.Close()
	deadline, _ := ctx.Deadline()
	conn.SetDeadline(deadline)
	if _, err := conn.Write([]byte("ping")); err != nil {
		t.Fatal(err)
	}
	reply := make([]byte, 4)
	if _, err := io.ReadFull(conn, reply); err != nil || string(reply) != "ping" {
		t.Fatalf("bad echo: %q %v", reply, err)
	}
}

func itoaLitePort(port uint16) string { return strconv.Itoa(int(port)) }

func testLiteDesktop(t *testing.T, ctx context.Context, r *h2tRuntime, address string) {
	t.Helper()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "vnc.html"), []byte("VNC test"), 0600); err != nil {
		t.Fatal(err)
	}
	var setup liteReply
	if err := startLiteDesktop(r, liteRequest{Address: address, Local: dir}, &setup); err != nil {
		t.Fatal(err)
	}
	defer stopLiteDesktop(uint64(setup.Port), setup.Password)
	host := net.JoinHostPort("127.0.0.1", itoaLitePort(setup.Port))
	origin := "http://" + host
	client := &http.Client{Timeout: 5 * time.Second}
	res, err := client.Get(origin + "/" + setup.Password + "/vnc.html")
	if err != nil {
		t.Fatal(err)
	}
	body, err := io.ReadAll(res.Body)
	res.Body.Close()
	if err != nil || res.StatusCode != 200 || string(body) != "VNC test" {
		t.Fatalf("viewer page unavailable: %v %s", err, res.Status)
	}
	settings, err := client.Get(origin + "/" + setup.Password + "/mandatory.json")
	if err != nil {
		t.Fatal(err)
	}
	var config map[string]any
	err = json.NewDecoder(settings.Body).Decode(&config)
	settings.Body.Close()
	if err != nil || settings.StatusCode != 200 || config["path"] != "stream" ||
		config["host"] != "" || config["autoconnect"] != true {
		t.Fatalf("viewer did not receive the private connection defaults: %v", err)
	}
	stream := "ws://" + host + "/" + setup.Password + "/stream"
	ws, bad, err := websocket.Dial(ctx, stream, &websocket.DialOptions{Subprotocols: []string{"binary"}, HTTPHeader: http.Header{"Origin": []string{"https://example.test"}}})
	if err == nil || bad == nil || bad.StatusCode != 403 {
		if ws != nil {
			ws.CloseNow()
		}
		t.Fatal("VNC bridge accepted another origin")
	}
	ws, _, err = websocket.Dial(ctx, stream, &websocket.DialOptions{Subprotocols: []string{"binary"}, HTTPHeader: http.Header{"Origin": []string{origin}}})
	if err != nil {
		t.Fatal(err)
	}
	checkLiteEcho(t, ctx, websocket.NetConn(ctx, ws, websocket.MessageBinary))
}

func testLiteSFTP(t *testing.T, ctx context.Context, r *h2tRuntime, peer *tsnet.Server, hostname string) {
	t.Helper()
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(key)
	if err != nil {
		t.Fatal(err)
	}
	root := t.TempDir()
	cfg := &ssh.ServerConfig{PasswordCallback: func(c ssh.ConnMetadata, password []byte) (*ssh.Permissions, error) {
		if c.User() == "test-user" && string(password) == "test-only" {
			return nil, nil
		}
		return nil, errors.New("rejected")
	}}
	cfg.AddHostKey(signer)
	ln, err := peer.Listen("tcp", ":2222")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer conn.Close()
				_, channels, reqs, err := ssh.NewServerConn(conn, cfg)
				if err != nil {
					return
				}
				go ssh.DiscardRequests(reqs)
				for ch := range channels {
					if ch.ChannelType() != "session" {
						_ = ch.Reject(ssh.UnknownChannelType, "session required")
						continue
					}
					stream, operations, err := ch.Accept()
					if err != nil {
						continue
					}
					go func() {
						defer stream.Close()
						op, open := <-operations
						if !open {
							return
						}
						if op.Type != "subsystem" || !strings.HasSuffix(string(op.Payload), "sftp") {
							_ = op.Reply(false, nil)
							return
						}
						_ = op.Reply(true, nil)
						server, err := sftp.NewServer(stream, sftp.WithServerWorkingDirectory(root))
						if err != nil {
							return
						}
						defer server.Close()
						_ = server.Serve()
					}()
				}
			}()
		}
	}()
	req := liteRequest{Action: "list", Address: net.JoinHostPort(hostname, "2222"), Username: "test-user", Password: "test-only", Protocol: "password", Path: root}
	var response liteReply
	if err = liteFiles(ctx, r, req, &response); err == nil || response.Fingerprint != ssh.FingerprintSHA256(signer.PublicKey()) {
		t.Fatal("expected first connection to request host-key verification")
	}
	req.Fingerprint = response.Fingerprint
	if err = liteFiles(ctx, r, req, &response); err != nil {
		t.Fatal(err)
	}
	local := t.TempDir()
	req.Action, req.Local, req.Path = "upload", filepath.Join(local, "source"), filepath.Join(root, "example.txt")
	if err = os.WriteFile(req.Local, []byte("SFTP test"), 0600); err != nil {
		t.Fatal(err)
	}
	if err = liteFiles(ctx, r, req, &response); err != nil {
		t.Fatal(err)
	}
	if err = liteFiles(ctx, r, req, &response); err == nil {
		t.Fatal("upload overwrote an existing file")
	}
	req.Action, req.Local = "download", filepath.Join(local, "download")
	if err = liteFiles(ctx, r, req, &response); err != nil {
		t.Fatal(err)
	}
	result, err := os.ReadFile(req.Local)
	if err != nil || string(result) != "SFTP test" {
		t.Fatalf("SFTP round trip failed: %q %v", result, err)
	}
}

func testLitePrivateHTTP(t *testing.T, ctx context.Context, r *h2tRuntime, peer *tsnet.Server, hostname string) {
	t.Helper()
	listener, err := peer.Listen("tcp", ":8081")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	page := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		_, _ = io.WriteString(w, "<h1>Private page</h1>")
	})}
	defer page.Close()
	go page.Serve(listener)
	var setup liteReply
	if err := startLiteProxy(ctx, r, "", &setup); err != nil {
		t.Fatal(err)
	}
	defer closeLiteProxy()
	dial, err := proxy.SOCKS5("tcp", net.JoinHostPort("127.0.0.1", itoaLitePort(setup.Port)),
		&proxy.Auth{User: "headtotail", Password: setup.Password}, proxy.Direct)
	if err != nil {
		t.Fatal(err)
	}
	transport := &http.Transport{DialContext: dial.(proxy.ContextDialer).DialContext}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport}
	req, err := http.NewRequestWithContext(ctx, "GET", "http://"+net.JoinHostPort(hostname, "8081")+"/", nil)
	if err != nil {
		t.Fatal(err)
	}
	res, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	body, err := io.ReadAll(res.Body)
	if err != nil || res.StatusCode != http.StatusOK || string(body) != "<h1>Private page</h1>" {
		t.Fatalf("private HTTP round trip failed: %d %q %v", res.StatusCode, body, err)
	}
}
