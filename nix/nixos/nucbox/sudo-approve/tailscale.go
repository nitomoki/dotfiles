package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"time"
)

type tailnet struct{ client *http.Client }

func newTailnet(socket string) *tailnet {
	return &tailnet{&http.Client{
		Timeout: 3 * time.Second,
		Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, "unix", socket)
		}},
	}}
}

// deviceFor は tailnet の IP を、設定にあるデバイスに対応づける。
func (t *tailnet) deviceFor(cfg *Config, ip netip.Addr) (*Device, error) {
	res, err := t.client.Get("http://local-tailscaled.sock/localapi/v0/status")
	if err != nil {
		return nil, err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("tailscaled: %s", res.Status)
	}
	var st struct {
		Peer map[string]struct {
			DNSName      string
			TailscaleIPs []netip.Addr
		}
	}
	if err := json.NewDecoder(res.Body).Decode(&st); err != nil {
		return nil, err
	}
	for _, p := range st.Peer {
		for _, a := range p.TailscaleIPs {
			if a != ip.Unmap() {
				continue
			}
			label, _, _ := strings.Cut(p.DNSName, ".")
			for i := range cfg.Devices {
				if cfg.Devices[i].Tailscale == label {
					return &cfg.Devices[i], nil
				}
			}
			return nil, fmt.Errorf("%s is not an approver", label)
		}
	}
	return nil, fmt.Errorf("%s is not in the tailnet", ip)
}
