package main

import (
	"encoding/json"
	"errors"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"sync"
	"time"
)

const (
	pollWait    = 25 * time.Second
	maxPending  = 4
	maxBodySize = 64 << 10
)

type pending struct {
	item   pendingItem
	device string
	result chan submitResponse
}

type server struct {
	cfg      *Config
	identify func(netip.Addr) (*Device, error)
	push     func(tok pushTokenRequest, id string, expires time.Time) error

	mu      sync.Mutex
	pending map[string]*pending
	polling map[string]int
	changed chan struct{}
}

func newServer(cfg *Config) *server {
	return &server{cfg: cfg, pending: map[string]*pending{}, polling: map[string]int{}, changed: make(chan struct{})}
}

func (s *server) broadcast() {
	close(s.changed)
	s.changed = make(chan struct{})
}

func decode(w http.ResponseWriter, r *http.Request, v any) bool {
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxBodySize)).Decode(v); err != nil {
		http.Error(w, "bad request", http.StatusBadRequest)
		return false
	}
	return true
}

func reply(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(v)
}

// localHandler は root のヘルパーだけがつなげる Unix ソケット用。
func (s *server) localHandler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /submit", s.submit)
	return mux
}

// deviceHandler は tailnet のデバイス用。
func (s *server) deviceHandler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/pending", s.asDevice(s.list))
	mux.HandleFunc("POST /v1/respond", s.asDevice(s.respond))
	mux.HandleFunc("POST /v1/push-token", s.asDevice(s.savePushToken))
	return mux
}

func (s *server) asDevice(h func(http.ResponseWriter, *http.Request, *Device)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		ap, err := netip.ParseAddrPort(r.RemoteAddr)
		if err != nil {
			http.Error(w, "forbidden", http.StatusForbidden)
			return
		}
		dev, err := s.identify(ap.Addr().Unmap())
		if err != nil {
			log.Printf("rejected %s: %v", ap.Addr(), err)
			http.Error(w, "forbidden", http.StatusForbidden)
			return
		}
		h(w, r, dev)
	}
}

func (s *server) submit(w http.ResponseWriter, r *http.Request) {
	var req submitRequest
	if !decode(w, r, &req) {
		return
	}
	dev := s.cfg.device(req.Device)
	expires := time.Unix(req.Expires, 0)
	if dev == nil || req.ID == "" {
		reply(w, submitResponse{Status: statusUnavailable})
		return
	}
	p := &pending{
		item:   pendingItem{ID: req.ID, Payload: req.Payload},
		device: dev.Name,
		result: make(chan submitResponse, 1),
	}
	s.mu.Lock()
	_, dup := s.pending[req.ID]
	online := s.polling[dev.Name] > 0
	if dup || len(s.pending) >= maxPending {
		s.mu.Unlock()
		reply(w, submitResponse{Status: statusUnavailable})
		return
	}
	s.pending[req.ID] = p
	s.broadcast()
	s.mu.Unlock()

	defer func() {
		s.mu.Lock()
		if _, ok := s.pending[req.ID]; ok {
			delete(s.pending, req.ID)
			s.broadcast()
		}
		s.mu.Unlock()
	}()

	if dev.Push {
		if err := s.notify(dev, req.ID, expires); err != nil {
			log.Printf("push to %s: %v", dev.Name, err)
			if !online {
				reply(w, submitResponse{Status: statusUnavailable})
				return
			}
		}
	} else if !online {
		reply(w, submitResponse{Status: statusUnavailable})
		return
	}

	timer := time.NewTimer(time.Until(expires))
	defer timer.Stop()
	select {
	case res := <-p.result:
		reply(w, res)
	case <-timer.C:
		reply(w, submitResponse{Status: statusExpired})
	case <-r.Context().Done():
	}
}

func (s *server) forDevice(name string) []pendingItem {
	items := []pendingItem{}
	for _, p := range s.pending {
		if p.device == name {
			items = append(items, p.item)
		}
	}
	return items
}

// list は要求が来るまで待ってから返す。?known=ID を付けると、その要求だけが残っている間も待つので、
// 承認画面を開いたまま取り消しや期限切れを知ることができる。
func (s *server) list(w http.ResponseWriter, r *http.Request, dev *Device) {
	known := r.URL.Query().Get("known")
	timer := time.NewTimer(pollWait)
	defer timer.Stop()

	s.mu.Lock()
	s.polling[dev.Name]++
	defer func() {
		s.mu.Lock()
		s.polling[dev.Name]--
		s.mu.Unlock()
	}()
	for {
		items := s.forDevice(dev.Name)
		changed := s.changed
		s.mu.Unlock()
		same := len(items) == 0 && known == "" || len(items) == 1 && items[0].ID == known
		if !same || r.URL.Query().Get("wait") == "0" {
			reply(w, items)
			return
		}
		select {
		case <-changed:
		case <-timer.C:
			reply(w, items)
			return
		case <-r.Context().Done():
			return
		}
		s.mu.Lock()
	}
}

func (s *server) respond(w http.ResponseWriter, r *http.Request, dev *Device) {
	var req respondRequest
	if !decode(w, r, &req) {
		return
	}
	s.mu.Lock()
	p, ok := s.pending[req.ID]
	if ok && p.device == dev.Name {
		delete(s.pending, req.ID)
		s.broadcast()
	}
	s.mu.Unlock()
	if !ok || p.device != dev.Name {
		http.Error(w, "no such request", http.StatusGone)
		return
	}
	if req.Approve {
		p.result <- submitResponse{Status: statusApproved, Signature: req.Signature}
	} else {
		p.result <- submitResponse{Status: statusDenied}
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *server) tokenPath(dev *Device) string {
	return filepath.Join(s.cfg.StateDir, "push-token-"+dev.Name+".json")
}

func (s *server) savePushToken(w http.ResponseWriter, r *http.Request, dev *Device) {
	var req pushTokenRequest
	if !decode(w, r, &req) {
		return
	}
	if !validPushToken(req.Token) {
		http.Error(w, "bad token", http.StatusBadRequest)
		return
	}
	b, _ := json.Marshal(req)
	tmp := s.tokenPath(dev) + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		http.Error(w, "cannot save", http.StatusInternalServerError)
		return
	}
	if err := os.Rename(tmp, s.tokenPath(dev)); err != nil {
		http.Error(w, "cannot save", http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *server) notify(dev *Device, id string, expires time.Time) error {
	if s.push == nil {
		return errors.New("APNs is not configured")
	}
	b, err := os.ReadFile(s.tokenPath(dev))
	if err != nil {
		return err
	}
	var tok pushTokenRequest
	if err := json.Unmarshal(b, &tok); err != nil {
		return err
	}
	return s.push(tok, id, expires)
}

func runServer(cfg *Config) error {
	s := newServer(cfg)
	tn := newTailnet(cfg.TailscaleSock)
	s.identify = func(ip netip.Addr) (*Device, error) { return tn.deviceFor(cfg, ip) }

	pusher, err := loadPusher(cfg.APNs)
	if err != nil {
		log.Printf("push disabled: %v", err)
	} else {
		s.push = pusher.send
	}

	if err := os.Remove(cfg.Socket); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	local, err := net.Listen("unix", cfg.Socket)
	if err != nil {
		return err
	}
	if err := os.Chmod(cfg.Socket, 0o600); err != nil {
		return err
	}
	remote, err := net.Listen("tcp", cfg.Listen)
	if err != nil {
		return err
	}
	errs := make(chan error, 2)
	for _, x := range []struct {
		l net.Listener
		h http.Handler
	}{{local, s.localHandler()}, {remote, s.deviceHandler()}} {
		srv := &http.Server{Handler: x.h, ReadHeaderTimeout: 5 * time.Second}
		go func() { errs <- srv.Serve(x.l) }()
	}
	return <-errs
}
