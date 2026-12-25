package main

import (
	"bytes"
	"errors"
	"net/netip"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// router は「今操作しているデバイス」の接続元 IP を推定する。/proc の環境変数や tmux の答えは
// ユーザー権限で偽装できるので、結果は要求の送り先にだけ使い、認可の根拠にはしない。
type router struct {
	proc string
	// tmux サーバーの PID とソケットを受け取り、list-clients の出力を返す。
	tmuxClients func(serverPID int, socket string) ([]byte, error)
}

func (r router) read(pid int, name string) []byte {
	b, _ := os.ReadFile(filepath.Join(r.proc, strconv.Itoa(pid), name))
	return b
}

func (r router) env(pid int, key string) string {
	for _, kv := range bytes.Split(r.read(pid, "environ"), []byte{0}) {
		if v, ok := bytes.CutPrefix(kv, []byte(key+"=")); ok {
			return string(v)
		}
	}
	return ""
}

func (r router) status(pid int, key string) string {
	for _, line := range strings.Split(string(r.read(pid, "status")), "\n") {
		if v, ok := strings.CutPrefix(line, key+":"); ok {
			return strings.TrimSpace(v)
		}
	}
	return ""
}

func (r router) ancestors(pid int) []int {
	var out []int
	for i := 0; pid > 1 && i < 64; i++ {
		out = append(out, pid)
		pid, _ = strconv.Atoi(r.status(pid, "PPid"))
	}
	return out
}

func (r router) source(sudoPID int) (netip.Addr, error) {
	chain := r.ancestors(sudoPID)
	for _, pid := range chain {
		if strings.HasPrefix(r.status(pid, "Name"), "tmux: server") {
			// tmux の中の SSH_CONNECTION はペインを作ったときの値で、今つないでいる端末とは限らない。
			socket, _, _ := strings.Cut(r.env(sudoPID, "TMUX"), ",")
			out, err := r.tmuxClients(pid, socket)
			if err != nil {
				return netip.Addr{}, err
			}
			client := latestClient(out)
			if client == 0 {
				return netip.Addr{}, errors.New("no attached tmux client")
			}
			return r.sshSource(r.ancestors(client))
		}
	}
	return r.sshSource(chain)
}

func (r router) sshSource(chain []int) (netip.Addr, error) {
	for _, pid := range chain {
		if f := strings.Fields(r.env(pid, "SSH_CONNECTION")); len(f) == 4 {
			return netip.ParseAddr(f[0])
		}
	}
	return netip.Addr{}, errors.New("no SSH_CONNECTION")
}

// latestClient は "PID 最終操作時刻" の行から、最後に操作されたクライアントの PID を返す。
func latestClient(out []byte) int {
	var pid int
	var latest int64 = -1
	for _, line := range strings.Split(string(out), "\n") {
		f := strings.Fields(line)
		if len(f) != 2 {
			continue
		}
		p, err1 := strconv.Atoi(f[0])
		t, err2 := strconv.ParseInt(f[1], 10, 64)
		if err1 == nil && err2 == nil && t > latest {
			pid, latest = p, t
		}
	}
	return pid
}
