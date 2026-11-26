package main

import "testing"

func TestCaptureHeadscaleRegistrationURL(t *testing.T) {
	r := &h2tRuntime{}
	control := "https://headscale.example.net"
	valid := "https://headscale.example.net/register/hskey-authreq-example"
	r.captureLoginLine("To start this tsnet server, restart with TS_AUTHKEY set, or go to: "+valid, control)
	if r.authURL != valid {
		t.Fatalf("got registration URL %q, want %q", r.authURL, valid)
	}
	r.captureLoginLine("https://wrong.example.net/register/hskey-authreq-wrong", control)
	if r.authURL != valid {
		t.Fatal("replaced registration URL with one from an untrusted host")
	}
	r.captureLoginLine("https://headscale.example.net/other/endpoint", control)
	if r.authURL != valid {
		t.Fatal("accepted non-registration URL")
	}
}
