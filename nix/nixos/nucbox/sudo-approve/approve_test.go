package main

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func newKey(t *testing.T) (*ecdsa.PrivateKey, string) {
	t.Helper()
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	b, err := k.PublicKey.Bytes()
	if err != nil {
		t.Fatal(err)
	}
	return k, base64.StdEncoding.EncodeToString(b)
}

func sign(t *testing.T, k *ecdsa.PrivateKey, raw []byte) []byte {
	t.Helper()
	d := sha256.Sum256(append([]byte(signingDomain), raw...))
	sig, err := ecdsa.SignASN1(rand.Reader, k, d[:])
	if err != nil {
		t.Fatal(err)
	}
	return sig
}

func challenge(t *testing.T, now time.Time) *Challenge {
	t.Helper()
	c, err := newChallenge(Payload{Device: "mac", Command: "sudo true"}, 45*time.Second, now)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func Test署名の検証(t *testing.T) {
	now := time.Now()
	key, pub := newKey(t)
	other, otherPub := newKey(t)
	mac := &Device{Name: "mac", PublicKeys: []string{pub}}

	t.Run("登録済みの鍵の署名は通る", func(t *testing.T) {
		c := challenge(t, now)
		if err := c.verify(mac, sign(t, key, c.Raw), now); err != nil {
			t.Fatal(err)
		}
	})
	bad := map[string]func(c *Challenge) error{
		"未登録の鍵の署名は拒否する": func(c *Challenge) error { return c.verify(mac, sign(t, other, c.Raw), now) },
		"空の署名は拒否する":     func(c *Challenge) error { return c.verify(mac, nil, now) },
		"期限切れの要求への署名は拒否する": func(c *Challenge) error {
			return c.verify(mac, sign(t, key, c.Raw), now.Add(45*time.Second))
		},
		"使用済みの要求への同じ署名の再送は拒否する": func(c *Challenge) error {
			sig := sign(t, key, c.Raw)
			if err := c.verify(mac, sig, now); err != nil {
				t.Fatal(err)
			}
			return c.verify(mac, sig, now)
		},
		"内容が同じでも別の要求への署名は拒否する": func(c *Challenge) error {
			return c.verify(mac, sign(t, key, challenge(t, now).Raw), now)
		},
		"要求先と違うデバイスの署名は拒否する": func(c *Challenge) error {
			return c.verify(&Device{Name: "iphone", PublicKeys: []string{otherPub}}, sign(t, other, c.Raw), now)
		},
		"用途を示す接頭辞の無い署名は拒否する": func(c *Challenge) error {
			d := sha256.Sum256(c.Raw)
			sig, _ := ecdsa.SignASN1(rand.Reader, key, d[:])
			return c.verify(mac, sig, now)
		},
	}
	for name, f := range bad {
		t.Run(name, func(t *testing.T) {
			if f(challenge(t, now)) == nil {
				t.Fatal("accepted")
			}
		})
	}
}

func Test承認画面のコマンド表示(t *testing.T) {
	for _, c := range []struct{ name, in, want string }{
		{"引数をそのまま並べる", "sudo\x00-k\x00true\x00", "sudo -k true"},
		{"argv0の偽装は表示しない", "sudo ls #\x00rm\x00-rf\x00/x\x00", "sudo rm -rf /x"},
		{"空白を含む引数は引用符で囲む", "sudo\x00sh\x00-c\x00echo 'a' b\x00", `sudo sh -c 'echo '\''a'\'' b'`},
		{"改行はエスケープする", "sudo\x00a\nb\x00", `sudo $"a\nb"`},
		{"文字の向きを変える制御文字はエスケープする", "sudo\x00a\u202eb\x00", `sudo $"a\u202eb"`},
		{"空の引数も見えるようにする", "sudo\x00a\x00\x00", "sudo a ''"},
	} {
		t.Run(c.name, func(t *testing.T) {
			got, err := displayCommand([]byte(c.in))
			if err != nil || got != c.want {
				t.Fatalf("got %q %v, want %q", got, err, c.want)
			}
		})
	}
	t.Run("長すぎるコマンドは省略せずエラーにする", func(t *testing.T) {
		if _, err := displayCommand([]byte("sudo\x00" + strings.Repeat("a", maxCommandBytes))); err == nil {
			t.Fatal("accepted")
		}
	})
}

type fakeProc struct {
	name string
	ppid int
	env  string
}

func procDir(t *testing.T, ps map[int]fakeProc) string {
	dir := t.TempDir()
	for pid, p := range ps {
		d := filepath.Join(dir, fmt.Sprint(pid))
		os.Mkdir(d, 0o755)
		os.WriteFile(filepath.Join(d, "status"), fmt.Appendf(nil, "Name:\t%s\nPPid:\t%d\n", p.name, p.ppid), 0o644)
		os.WriteFile(filepath.Join(d, "environ"), []byte(p.env), 0o644)
	}
	return dir
}

func Test操作中のデバイスの判定(t *testing.T) {
	const macIP, phoneIP = "100.64.0.1", "100.64.0.2"
	ps := map[int]fakeProc{
		10: {"tmux: server", 1, ""},
		11: {"zsh", 10, "SSH_CONNECTION=" + macIP + " 1 100.64.0.9 22"},
		12: {"sudo", 11, "TMUX=/run/x/default,10,0\x00SSH_CONNECTION=" + macIP + " 1 100.64.0.9 22"},
		20: {"mosh-server", 1, "SSH_CONNECTION=" + macIP + " 1 100.64.0.9 22"},
		21: {"tmux: client", 20, ""},
		30: {"mosh-server", 1, "A=b\x00SSH_CONNECTION=" + phoneIP + " 1 100.64.0.9 22"},
		31: {"tmux: client", 30, ""},
		40: {"bash", 1, "SSH_CONNECTION=" + phoneIP + " 1 100.64.0.9 22"},
		41: {"sudo", 40, ""},
		50: {"sudo", 1, ""},
	}
	for _, c := range []struct {
		name, clients string
		sudo          int
		want          string
	}{
		{"tmuxでは最後に操作したクライアントの接続元になる", "21 100\n31 200\n", 12, phoneIP},
		{"最後の操作がMacならMacになる", "21 300\n31 200\n", 12, macIP},
		{"クライアントがつながっていなければ不明になる", "", 12, ""},
		{"tmuxの外では祖先のSSH接続元になる", "", 41, phoneIP},
		{"SSH経由でなければ不明になる", "", 50, ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			r := router{proc: procDir(t, ps), tmuxClients: func(pid int, sock string) ([]byte, error) {
				if pid != 10 || sock != "/run/x/default" {
					t.Errorf("tmux called with %d %q", pid, sock)
				}
				return []byte(c.clients), nil
			}}
			ip, err := r.source(c.sudo)
			if c.want == "" {
				if err == nil {
					t.Fatalf("got %s, want error", ip)
				}
				return
			}
			if err != nil || ip.String() != c.want {
				t.Fatalf("got %s %v, want %s", ip, err, c.want)
			}
		})
	}
}

// harness は httptest の接続元（127.0.0.1）を、テストが選んだデバイスとして扱う。
type harness struct {
	*server
	local, remote *httptest.Server
	as            *Device
}

func newHarness(t *testing.T) *harness {
	cfg := &Config{StateDir: t.TempDir(), Devices: []Device{{Name: "mac"}, {Name: "iphone", Push: true}}}
	h := &harness{server: newServer(cfg)}
	h.as = cfg.device("mac")
	h.identify = func(netip.Addr) (*Device, error) {
		if h.as == nil {
			return nil, errors.New("unknown")
		}
		return h.as, nil
	}
	h.local, h.remote = httptest.NewServer(h.localHandler()), httptest.NewServer(h.deviceHandler())
	t.Cleanup(func() {
		h.local.CloseClientConnections()
		h.local.Close()
		h.remote.CloseClientConnections()
		h.remote.Close()
	})
	return h
}

func post(t *testing.T, url string, body any) *http.Response {
	b, _ := json.Marshal(body)
	res, err := http.Post(url, "application/json", bytes.NewReader(b))
	if err != nil {
		t.Error(err)
		return &http.Response{Body: http.NoBody}
	}
	return res
}

func (h *harness) submitAsync(t *testing.T, id, dev string, ttl time.Duration) chan submitResponse {
	out := make(chan submitResponse, 1)
	go func() {
		res := post(t, h.local.URL+"/submit", submitRequest{ID: id, Device: dev, Payload: []byte("{}"), Expires: time.Now().Add(ttl).Unix()})
		defer res.Body.Close()
		var r submitResponse
		json.NewDecoder(res.Body).Decode(&r)
		out <- r
	}()
	return out
}

func (h *harness) poll(t *testing.T, query string) []pendingItem {
	res, err := http.Get(h.remote.URL + "/v1/pending" + query)
	if err != nil {
		t.Error(err)
		return nil
	}
	defer res.Body.Close()
	var items []pendingItem
	json.NewDecoder(res.Body).Decode(&items)
	return items
}

func (h *harness) waitPolling(dev string) {
	for {
		h.mu.Lock()
		n := h.polling[dev]
		h.mu.Unlock()
		if n > 0 {
			return
		}
		time.Sleep(time.Millisecond)
	}
}

func Test中継(t *testing.T) {
	t.Run("待っているデバイスに要求が届き署名が返る", func(t *testing.T) {
		h := newHarness(t)
		got := make(chan []pendingItem, 1)
		go func() { got <- h.poll(t, "") }()
		h.waitPolling("mac")
		res := h.submitAsync(t, "a", "mac", time.Minute)
		if items := <-got; len(items) != 1 || items[0].ID != "a" {
			t.Fatalf("items %v", items)
		}
		if r := post(t, h.remote.URL+"/v1/respond", respondRequest{ID: "a", Approve: true, Signature: []byte("s")}); r.StatusCode != 204 {
			t.Fatal(r.Status)
		}
		if r := <-res; r.Status != statusApproved || string(r.Signature) != "s" {
			t.Fatalf("%+v", r)
		}
		if r := post(t, h.remote.URL+"/v1/respond", respondRequest{ID: "a", Approve: true}); r.StatusCode != http.StatusGone {
			t.Fatalf("2 回目の応答が %s", r.Status)
		}
	})
	t.Run("Macが待っていなければすぐに届かないと返す", func(t *testing.T) {
		h := newHarness(t)
		if r := <-h.submitAsync(t, "a", "mac", time.Minute); r.Status != statusUnavailable {
			t.Fatalf("%+v", r)
		}
	})
	t.Run("通知を送れずアプリも開いていなければすぐに届かないと返す", func(t *testing.T) {
		h := newHarness(t)
		if r := <-h.submitAsync(t, "a", "iphone", time.Minute); r.Status != statusUnavailable {
			t.Fatalf("%+v", r)
		}
	})
	t.Run("通知を受けたデバイスの拒否が返る", func(t *testing.T) {
		h := newHarness(t)
		h.as = h.cfg.device("iphone")
		pushed := make(chan string, 1)
		h.push = func(tok pushTokenRequest, id string, _ time.Time) error { pushed <- tok.Token; return nil }
		token := strings.Repeat("ab", 32)
		if r := post(t, h.remote.URL+"/v1/push-token", pushTokenRequest{Token: token, Sandbox: true}); r.StatusCode != 204 {
			t.Fatal(r.Status)
		}
		res := h.submitAsync(t, "a", "iphone", time.Minute)
		if got := <-pushed; got != token {
			t.Fatal(got)
		}
		post(t, h.remote.URL+"/v1/respond", respondRequest{ID: "a"})
		if r := <-res; r.Status != statusDenied {
			t.Fatalf("%+v", r)
		}
	})
	t.Run("別のデバイス宛ての要求は見えず答えられない", func(t *testing.T) {
		h := newHarness(t)
		h.push = func(pushTokenRequest, string, time.Time) error { return nil }
		os.WriteFile(h.tokenPath(h.cfg.device("iphone")), []byte("{}"), 0o600)
		res := h.submitAsync(t, "a", "iphone", time.Minute)
		for {
			h.mu.Lock()
			n := len(h.pending)
			h.mu.Unlock()
			if n == 1 {
				break
			}
			time.Sleep(time.Millisecond)
		}
		if items := h.poll(t, "?wait=0"); len(items) != 0 {
			t.Fatalf("items %v", items)
		}
		if r := post(t, h.remote.URL+"/v1/respond", respondRequest{ID: "a", Approve: true}); r.StatusCode != http.StatusGone {
			t.Fatal(r.Status)
		}
		h.as = h.cfg.device("iphone")
		post(t, h.remote.URL+"/v1/respond", respondRequest{ID: "a"})
		if r := <-res; r.Status != statusDenied {
			t.Fatalf("%+v", r)
		}
	})
	t.Run("期限が来たら時間切れを返し要求を消す", func(t *testing.T) {
		h := newHarness(t)
		go h.poll(t, "")
		h.waitPolling("mac")
		if r := <-h.submitAsync(t, "a", "mac", time.Second); r.Status != statusExpired {
			t.Fatalf("%+v", r)
		}
		if items := h.poll(t, "?wait=0"); len(items) != 0 {
			t.Fatalf("items %v", items)
		}
	})
	t.Run("登録されていない接続元は拒否する", func(t *testing.T) {
		h := newHarness(t)
		h.as = nil
		res, err := http.Get(h.remote.URL + "/v1/pending?wait=0")
		if err != nil || res.StatusCode != http.StatusForbidden {
			t.Fatal(res.Status, err)
		}
	})
}

func TestAPNsの認証トークンは公開鍵で検証でき使い回される(t *testing.T) {
	key, _ := newKey(t)
	p := &pusher{cfg: APNs{KeyID: "K", TeamID: "T"}, key: key}
	now := time.Now()
	a, _ := p.token(now)
	b, _ := p.token(now.Add(44 * time.Minute))
	c, _ := p.token(now.Add(46 * time.Minute))
	if a != b || a == c {
		t.Fatal("reuse window")
	}
	if len(strings.Split(a, ".")) != 3 {
		t.Fatal(a)
	}
}

func Test通知はコマンドを含まず端末側で書き足せる形で送る(t *testing.T) {
	key, _ := newKey(t)
	var got struct {
		APS map[string]any `json:"aps"`
	}
	var raw bytes.Buffer
	srv := httptest.NewServer(http.HandlerFunc(func(_ http.ResponseWriter, r *http.Request) { raw.ReadFrom(r.Body) }))
	defer srv.Close()
	p := &pusher{key: key, client: srv.Client(), hosts: map[bool]string{true: srv.URL}}
	if err := p.send(pushTokenRequest{Token: "ab", Sandbox: true}, "secret-id", time.Now()); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(raw.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if got.APS["mutable-content"] != 1.0 || strings.Contains(raw.String(), "secret-id") {
		t.Fatal(raw.String())
	}
}
