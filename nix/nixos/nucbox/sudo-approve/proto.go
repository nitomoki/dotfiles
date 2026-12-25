package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

// 同じ鍵で別の用途の署名を作らせて流用されないよう、署名対象の先頭に必ず付ける。
const signingDomain = "nucbox-sudo-approve-v1\x00"

const maxCommandBytes = 4096

type Config struct {
	User           string   `json:"user"`
	Host           string   `json:"host"`
	TimeoutSeconds int      `json:"timeoutSeconds"`
	Socket         string   `json:"socket"`
	Listen         string   `json:"listen"`
	StateDir       string   `json:"stateDir"`
	TailscaleSock  string   `json:"tailscaleSocket"`
	Devices        []Device `json:"devices"`
	APNs           APNs     `json:"apns"`
}

type Device struct {
	Name string `json:"name"`
	// MagicDNS 名の先頭のラベル。
	Tailscale string `json:"tailscale"`
	Push      bool   `json:"push"`
	// P-256 公開鍵の X9.63 形式（65 バイト）を base64 にしたもの。
	PublicKeys []string `json:"publicKeys"`
}

type APNs struct {
	KeyID  string `json:"keyId"`
	TeamID string `json:"teamId"`
	Topic  string `json:"topic"`
}

func loadConfig(path string) (*Config, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var c Config
	if err := json.Unmarshal(b, &c); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	if c.TimeoutSeconds <= 0 || c.User == "" || c.Socket == "" {
		return nil, fmt.Errorf("%s: user, socket, timeoutSeconds are required", path)
	}
	return &c, nil
}

func (c *Config) device(name string) *Device {
	for i := range c.Devices {
		if c.Devices[i].Name == name {
			return &c.Devices[i]
		}
	}
	return nil
}

// Payload は署名の対象であり、承認画面に表示する内容でもある。
type Payload struct {
	Nonce   string `json:"nonce"`
	Device  string `json:"device"`
	Host    string `json:"host"`
	User    string `json:"user"`
	Command string `json:"command"`
	Cwd     string `json:"cwd"`
	TTY     string `json:"tty"`
	Issued  int64  `json:"issued"`
	Expires int64  `json:"expires"`
}

// Challenge は 1 回の sudo に対応する。送ったバイト列そのものを手元に持ち、返ってきた署名を
// それに対して検証するので、過去の署名や別の要求への署名は通らない。
type Challenge struct {
	Payload Payload
	Raw     []byte
	expires time.Time
	used    bool
}

func newChallenge(p Payload, ttl time.Duration, now time.Time) (*Challenge, error) {
	nonce := make([]byte, 32)
	if _, err := rand.Read(nonce); err != nil {
		return nil, err
	}
	p.Nonce = base64.RawURLEncoding.EncodeToString(nonce)
	p.Issued = now.Unix()
	p.Expires = now.Add(ttl).Unix()
	raw, err := json.Marshal(p)
	if err != nil {
		return nil, err
	}
	return &Challenge{Payload: p, Raw: raw, expires: now.Add(ttl)}, nil
}

func (c *Challenge) verify(dev *Device, sig []byte, now time.Time) error {
	if c.used {
		return errors.New("challenge already used")
	}
	if !now.Before(c.expires) {
		return errors.New("challenge expired")
	}
	if dev == nil || dev.Name != c.Payload.Device {
		return errors.New("wrong device")
	}
	digest := sha256.Sum256(append([]byte(signingDomain), c.Raw...))
	for _, k := range dev.PublicKeys {
		pub, err := parsePublicKey(k)
		if err != nil {
			continue
		}
		if ecdsa.VerifyASN1(pub, digest[:], sig) {
			c.used = true
			return nil
		}
	}
	return errors.New("signature does not match any enrolled key")
}

func parsePublicKey(s string) (*ecdsa.PublicKey, error) {
	b, err := base64.StdEncoding.DecodeString(s)
	if err != nil {
		return nil, err
	}
	return ecdsa.ParseUncompressedPublicKey(elliptic.P256(), b)
}

// displayCommand は /proc/<pid>/cmdline を承認画面用の 1 行にする。argv[0] は呼び出し側が自由に
// 決められ、別のコマンドに見せかけられるので表示しない。
func displayCommand(cmdline []byte) (string, error) {
	args := strings.Split(strings.TrimSuffix(string(cmdline), "\x00"), "\x00")
	name := "sudo"
	if strings.HasSuffix(args[0], "sudoedit") {
		name = "sudoedit"
	}
	out := name
	for _, a := range args[1:] {
		out += " " + quoteArg(a)
	}
	// 省略して表示すると、見えていない部分を承認させることになる。
	if len(out) > maxCommandBytes {
		return "", errors.New("command is too long to display")
	}
	return out, nil
}

func quoteArg(s string) string {
	if s == "" {
		return "''"
	}
	plain, printable := true, utf8.ValidString(s)
	for _, r := range s {
		if !unicode.IsPrint(r) {
			printable = false
		}
		if !(r < 128 && (unicode.IsLetter(r) || unicode.IsDigit(r) || strings.ContainsRune("-_./=:@%+,#~^", r))) {
			plain = false
		}
	}
	switch {
	case plain:
		return s
	case printable:
		return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
	default:
		// 改行や文字の向きを変える制御文字で、表示を偽装できないようにする。
		return "$" + strconv.QuoteToGraphic(s)
	}
}

type submitRequest struct {
	ID      string `json:"id"`
	Device  string `json:"device"`
	Payload []byte `json:"payload"`
	Expires int64  `json:"expires"`
}

const (
	statusApproved    = "approved"
	statusDenied      = "denied"
	statusExpired     = "expired"
	statusUnavailable = "unavailable"
)

type submitResponse struct {
	Status    string `json:"status"`
	Signature []byte `json:"signature,omitempty"`
}

type pendingItem struct {
	ID      string `json:"id"`
	Payload []byte `json:"payload"`
}

type respondRequest struct {
	ID        string `json:"id"`
	Approve   bool   `json:"approve"`
	Signature []byte `json:"signature,omitempty"`
}

type pushTokenRequest struct {
	Token   string `json:"token"`
	Sandbox bool   `json:"sandbox"`
}
