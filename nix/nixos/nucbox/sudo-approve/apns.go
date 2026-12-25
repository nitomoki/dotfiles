package main

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"sync"
	"time"
)

const apnsCredential = "sudo-approve.apns-p8"

var pushTokenPattern = regexp.MustCompile(`^[0-9a-f]{64,200}$`)

func validPushToken(s string) bool { return pushTokenPattern.MatchString(s) }

type pusher struct {
	cfg    APNs
	key    *ecdsa.PrivateKey
	client *http.Client
	hosts  map[bool]string

	mu      sync.Mutex
	jwt     string
	created time.Time
}

func loadPusher(cfg APNs) (*pusher, error) {
	if cfg.KeyID == "" || cfg.TeamID == "" || cfg.Topic == "" {
		return nil, errors.New("apns.keyId, teamId, topic are not set")
	}
	b, err := os.ReadFile(filepath.Join(os.Getenv("CREDENTIALS_DIRECTORY"), apnsCredential))
	if err != nil {
		return nil, err
	}
	block, _ := pem.Decode(b)
	if block == nil {
		return nil, errors.New("APNs key is not PEM")
	}
	k, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, err
	}
	key, ok := k.(*ecdsa.PrivateKey)
	if !ok {
		return nil, errors.New("APNs key is not ECDSA")
	}
	return &pusher{
		cfg: cfg, key: key,
		client: &http.Client{Timeout: 8 * time.Second},
		hosts:  map[bool]string{true: "https://api.sandbox.push.apple.com", false: "https://api.push.apple.com"},
	}, nil
}

// token は APNs の認証トークンを返す。Apple は 1 時間を超えたトークンと、頻繁すぎる再発行の
// どちらも拒否するので、間を取って使い回す。
func (p *pusher) token(now time.Time) (string, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.jwt != "" && now.Sub(p.created) < 45*time.Minute {
		return p.jwt, nil
	}
	h, _ := json.Marshal(map[string]string{"alg": "ES256", "kid": p.cfg.KeyID})
	c, _ := json.Marshal(map[string]any{"iss": p.cfg.TeamID, "iat": now.Unix()})
	enc := base64.RawURLEncoding
	body := enc.EncodeToString(h) + "." + enc.EncodeToString(c)
	digest := sha256.Sum256([]byte(body))
	r, s, err := ecdsa.Sign(rand.Reader, p.key, digest[:])
	if err != nil {
		return "", err
	}
	sig := make([]byte, 64)
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])
	p.jwt, p.created = body+"."+enc.EncodeToString(sig), now
	return p.jwt, nil
}

// send の本文は Apple のサーバーを通るので、コマンドは載せない。アプリの拡張が
// tailnet 経由で取得して書き足す。取得できなければ、下の文面のまま表示される。
func (p *pusher) send(tok pushTokenRequest, id string, expires time.Time) error {
	jwt, err := p.token(time.Now())
	if err != nil {
		return err
	}
	body, _ := json.Marshal(map[string]any{"aps": map[string]any{
		// アプリの拡張が表示前にコマンドを書き足せるようにする。
		"mutable-content":    1,
		"alert":              map[string]string{"title": "sudo の承認要求", "body": "タップして内容を確認"},
		"sound":              "default",
		"interruption-level": "time-sensitive",
	}})
	req, err := http.NewRequest("POST", p.hosts[tok.Sandbox]+"/3/device/"+tok.Token, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("authorization", "bearer "+jwt)
	req.Header.Set("apns-topic", p.cfg.Topic)
	req.Header.Set("apns-push-type", "alert")
	req.Header.Set("apns-priority", "10")
	req.Header.Set("apns-expiration", strconv.FormatInt(expires.Unix(), 10))
	req.Header.Set("apns-collapse-id", "sudo-approve")
	res, err := p.client.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(io.LimitReader(res.Body, 1024))
		return fmt.Errorf("APNs: %s %s", res.Status, b)
	}
	return nil
}
