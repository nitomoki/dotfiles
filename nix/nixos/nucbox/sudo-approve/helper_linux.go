package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

// runHelper は承認されたときだけ 0 を返す。それ以外はすべて 1 で、PAM が次のパスワード認証に進む。
func runHelper(cfg *Config) int {
	if os.Geteuid() != 0 || os.Getenv("PAM_TYPE") != "auth" || os.Getenv("PAM_USER") != cfg.User {
		return 1
	}
	sudoPID := os.Getppid()
	marker := fallbackMarker(sudoPID)
	if _, err := os.Stat(marker); err == nil {
		return 1
	}
	term := openTerminal(sudoPID, os.Getenv("PAM_TTY"))
	defer term.close()

	ok, msg := approve(cfg, sudoPID, term)
	if msg != "" {
		term.printf("%s\r\n", msg)
	}
	if ok {
		return 0
	}
	os.WriteFile(marker, nil, 0o600)
	return 1
}

const markerDir = "/run/sudo-approve-helper"

// fallbackMarker は、この sudo がすでにパスワードへ切り替わったことを示すファイルのパスを返す。
// sudo はパスワードを間違えるたびに PAM を最初からやり直すので、覚えておかないと毎回承認を求めてしまう。
// PID は使い回されるので開始時刻も名前に含める。
func fallbackMarker(sudoPID int) string {
	entries, _ := os.ReadDir(markerDir)
	for _, e := range entries {
		pid, _, _ := strings.Cut(e.Name(), "-")
		if _, err := os.Stat("/proc/" + pid); err != nil {
			os.Remove(filepath.Join(markerDir, e.Name()))
		}
	}
	start := "0"
	if f := statFields(sudoPID); len(f) > 19 {
		start = f[19]
	}
	return filepath.Join(markerDir, fmt.Sprintf("%d-%s", sudoPID, start))
}

func approve(cfg *Config, sudoPID int, term *terminal) (bool, string) {
	u, err := user.Lookup(cfg.User)
	if err != nil {
		return false, ""
	}
	rt := router{proc: "/proc", tmuxClients: func(pid int, socket string) ([]byte, error) {
		return listTmuxClients(u, pid, socket)
	}}
	ip, err := rt.source(sudoPID)
	if err != nil {
		return false, ""
	}
	dev, err := newTailnet(cfg.TailscaleSock).deviceFor(cfg, ip)
	if err != nil || len(dev.PublicKeys) == 0 {
		return false, ""
	}
	cmdline, err := os.ReadFile(fmt.Sprintf("/proc/%d/cmdline", sudoPID))
	if err != nil {
		return false, ""
	}
	command, err := displayCommand(cmdline)
	if err != nil {
		return false, "生体認証: コマンドが長すぎて確認画面に出せないので、パスワードを使います"
	}
	cwd, _ := os.Readlink(fmt.Sprintf("/proc/%d/cwd", sudoPID))

	ttl := time.Duration(cfg.TimeoutSeconds) * time.Second
	ch, err := newChallenge(Payload{
		Device: dev.Name, Host: cfg.Host, User: cfg.User,
		Command: command, Cwd: cwd, TTY: os.Getenv("PAM_TTY"),
	}, ttl, time.Now())
	if err != nil {
		return false, ""
	}

	ctx, cancel := context.WithTimeout(context.Background(), ttl)
	defer cancel()
	// setsid されているので、端末を閉じたときの SIGHUP も sudo の終了も届かない。親を見て気づく。
	go func() {
		for ctx.Err() == nil {
			if os.Getppid() != sudoPID {
				cancel()
			}
			time.Sleep(500 * time.Millisecond)
		}
	}()
	term.printf("%s で承認してください（Enter でパスワード入力に切り替え）\r\n", dev.Name)
	go term.waitForKey(cancel)

	res, err := submit(ctx, cfg, ch)
	if ctx.Err() == context.Canceled {
		return false, ""
	}
	if err != nil {
		if ctx.Err() != nil {
			return false, "生体認証: 時間切れです"
		}
		return false, "生体認証: 承認サービスに接続できません"
	}
	switch res.Status {
	case statusApproved:
		if err := ch.verify(dev, res.Signature, time.Now()); err != nil {
			return false, "生体認証: 署名を確認できませんでした（" + err.Error() + "）"
		}
		return true, ""
	case statusDenied:
		return false, "生体認証: 拒否されました"
	case statusExpired:
		return false, "生体認証: 時間切れです"
	default:
		return false, "生体認証: " + dev.Name + " に届きません"
	}
}

func submit(ctx context.Context, cfg *Config, ch *Challenge) (*submitResponse, error) {
	client := &http.Client{Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		var d net.Dialer
		return d.DialContext(ctx, "unix", cfg.Socket)
	}}}
	body, _ := json.Marshal(submitRequest{
		ID: ch.Payload.Nonce, Device: ch.Payload.Device, Payload: ch.Raw, Expires: ch.Payload.Expires,
	})
	req, err := http.NewRequestWithContext(ctx, "POST", "http://local/submit", bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	res, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer res.Body.Close()
	var out submitResponse
	return &out, json.NewDecoder(res.Body).Decode(&out)
}

// listTmuxClients は、動いている tmux サーバーと同じバイナリをユーザー権限で実行する。
// PATH の tmux だと、更新直後にサーバーと版が食い違って話せないことがある。
func listTmuxClients(u *user.User, serverPID int, socket string) ([]byte, error) {
	uid, err1 := strconv.ParseUint(u.Uid, 10, 32)
	gid, err2 := strconv.ParseUint(u.Gid, 10, 32)
	if err1 != nil || err2 != nil || uid == 0 {
		return nil, fmt.Errorf("bad user %s", u.Username)
	}
	exe, err := os.Readlink(fmt.Sprintf("/proc/%d/exe", serverPID))
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	args := []string{"list-clients", "-F", "#{client_pid} #{client_activity}"}
	if filepath.IsAbs(socket) {
		args = append([]string{"-S", socket}, args...)
	}
	cmd := exec.CommandContext(ctx, strings.TrimSuffix(exe, " (deleted)"), args...)
	cmd.Env = []string{"HOME=" + u.HomeDir, "LC_ALL=C.UTF-8", "TMUX_TMPDIR=/run/user/" + u.Uid}
	cmd.Dir = "/"
	cmd.WaitDelay = time.Second
	cmd.SysProcAttr = &syscall.SysProcAttr{Credential: &syscall.Credential{Uid: uint32(uid), Gid: uint32(gid)}}
	return cmd.Output()
}

type terminal struct {
	f     *os.File
	saved *syscall.Termios
}

// openTerminal は sudo を打った端末を開く。端末が無い（Claude Code など）ときは何もしない terminal を返す。
// pam_exec が setsid するので /dev/tty は使えない。
func openTerminal(sudoPID int, path string) *terminal {
	t := &terminal{}
	if !strings.HasPrefix(path, "/dev/") {
		return t
	}
	f, err := os.OpenFile(path, os.O_RDWR|syscall.O_NOCTTY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return t
	}
	t.f = f
	// バックグラウンドの sudo が端末を読むと、前面で打っている文字を横取りしてしまう。
	if !isForeground(sudoPID) {
		return t
	}
	var saved syscall.Termios
	if ioctl(f, syscall.TCGETS, &saved) != nil {
		return t
	}
	raw := saved
	// ISIG を切るのは、Ctrl-C のシグナルが別セッションのこのプロセスには届かないため。文字として読む。
	raw.Lflag &^= syscall.ICANON | syscall.ECHO | syscall.ISIG
	raw.Cc[syscall.VMIN], raw.Cc[syscall.VTIME] = 1, 0
	const tcsetsf = 0x5404 // 先行入力の Enter で即座にパスワードへ切り替わらないよう、入力を捨ててから設定する
	if ioctl(f, tcsetsf, &raw) != nil {
		return t
	}
	t.saved = &saved
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGTERM, syscall.SIGHUP, syscall.SIGINT)
	go func() { <-sig; t.close(); os.Exit(1) }()
	return t
}

func (t *terminal) close() {
	if t.saved != nil {
		ioctl(t.f, syscall.TCSETS, t.saved)
	}
}

func (t *terminal) printf(format string, a ...any) {
	if t.f != nil {
		fmt.Fprintf(t.f, format, a...)
	}
}

func (t *terminal) waitForKey(cancel func()) {
	if t.saved == nil {
		return
	}
	b := make([]byte, 1)
	for {
		n, err := t.f.Read(b)
		if err != nil {
			return
		}
		if n == 1 && (b[0] == '\r' || b[0] == '\n' || b[0] == 3) {
			cancel()
			return
		}
	}
}

func isForeground(pid int) bool {
	f := statFields(pid)
	return len(f) > 5 && f[2] == f[5]
}

// statFields は /proc/<pid>/stat の 3 番目（状態）以降を返す。2 番目のコマンド名は空白や括弧を
// 含みうるので、最後の ")" より後ろを数える。
func statFields(pid int) []string {
	b, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return nil
	}
	return strings.Fields(string(b[bytes.LastIndexByte(b, ')')+1:]))
}

func ioctl(f *os.File, req uintptr, t *syscall.Termios) error {
	c, err := f.SyscallConn()
	if err != nil {
		return err
	}
	var errno syscall.Errno
	if err := c.Control(func(fd uintptr) {
		_, _, errno = syscall.Syscall(syscall.SYS_IOCTL, fd, req, uintptr(unsafe.Pointer(t)))
	}); err != nil {
		return err
	}
	if errno != 0 {
		return errno
	}
	return nil
}
