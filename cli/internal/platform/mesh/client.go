package mesh

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"syscall"
	"time"
)

const MaxLine = 64 << 10

type Request struct {
	Op      string `json:"op"`
	Ticket  string `json:"ticket,omitempty"`
	Name    string `json:"name,omitempty"`
	Code    string `json:"code,omitempty"`
	Service string `json:"service,omitempty"`
}

type Identity struct {
	Name string `json:"name"`
	ID   string `json:"id"`
}

type Peer struct {
	Identity

	Online bool `json:"online"`
}

type Index struct {
	OK    bool      `json:"ok"`
	Self  *Identity `json:"self,omitempty"`
	Peers []Peer    `json:"peers"`
}

type Reply struct {
	Index
	Identity

	Ticket    string `json:"ticket"`
	ExpiresAt int64  `json:"expires_at"`
	Code      string `json:"code"`
	Pending   []struct {
		Identity

		Code string `json:"code"`
	} `json:"pending"`
	Raw json.RawMessage `json:"-"`
}

// Resolve once before attachment. A later dial must not follow a reassigned name.
func (i Index) Resolve(name string) (string, error) {
	var id string
	for _, peer := range i.Peers {
		if peer.Name != name && peer.ID != name {
			continue
		}
		if id != "" {
			return "", fmt.Errorf("ambiguous machine %q; use a full ID", name)
		}
		if !ValidID(peer.ID) {
			return "", errors.New("invalid mesh machine ID")
		}
		id = peer.ID
	}
	if id == "" {
		return "", fmt.Errorf("no paired machine %q; check albedo machines", name)
	}
	return id, nil
}

// Only wait for startup before sending anything. The response may have been
// lost after a one-shot invitation or acceptance took effect.
func (c Client) connect(ctx context.Context) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	for {
		conn, err := (&net.Dialer{}).DialContext(ctx, "unix", c.path("control.sock"))
		if !errors.Is(err, os.ErrNotExist) && !errors.Is(err, syscall.ECONNREFUSED) {
			return conn, err
		}
		select {
		case <-ctx.Done():
			return nil, fmt.Errorf("mesh control socket unavailable: %w", err)
		case <-time.After(100 * time.Millisecond):
		}
	}
}

type stream struct {
	net.Conn

	reader *bufio.Reader
}

func (s *stream) Read(p []byte) (int, error) { return s.reader.Read(p) }

func (s *stream) exchange(ctx context.Context, line []byte) (Reply, error) {
	deadline, _ := ctx.Deadline()
	if err := s.SetDeadline(deadline); err != nil {
		return Reply{}, err
	}
	stop := context.AfterFunc(ctx, func() { _ = s.Close() })
	defer stop()
	if _, err := s.Write(append(line, '\n')); err != nil {
		return Reply{}, err
	}
	raw, err := s.reader.ReadSlice('\n')
	if err != nil {
		return Reply{}, fmt.Errorf("reading mesh control reply: %w", err)
	}
	var result struct {
		OK    bool   `json:"ok"`
		Error string `json:"error"`
	}
	if err = json.Unmarshal(raw, &result); err != nil {
		return Reply{}, err
	}
	if !result.OK {
		return Reply{}, fmt.Errorf("mesh: %s", result.Error)
	}
	return Reply{Raw: raw}, s.SetDeadline(time.Time{})
}

func (c Client) open(ctx context.Context, request any) (Reply, net.Conn, error) {
	line, err := json.Marshal(request)
	if err != nil {
		return Reply{}, nil, err
	}
	if len(line) >= MaxLine {
		return Reply{}, nil, errors.New("mesh control request exceeds 64 KiB")
	}
	if err = c.RequireEnabled(); err != nil {
		return Reply{}, nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()
	conn, err := c.connect(ctx)
	if err != nil {
		return Reply{}, nil, err
	}
	s := &stream{Conn: conn, reader: bufio.NewReaderSize(conn, MaxLine)}
	result, err := s.exchange(ctx, line)
	if err != nil {
		_ = conn.Close()
		return Reply{}, nil, err
	}
	return result, s, nil
}

func (c Client) Call(ctx context.Context, request Request) (Reply, error) {
	result, err := c.request(ctx, request)
	if err != nil {
		return Reply{}, err
	}
	err = json.Unmarshal(result.Raw, &result)
	return result, err
}

func (c Client) Raw(ctx context.Context, request json.RawMessage) (json.RawMessage, error) {
	result, err := c.request(ctx, request)
	return result.Raw, err
}

func (c Client) request(ctx context.Context, request any) (Reply, error) {
	result, conn, err := c.open(ctx, request)
	if err != nil {
		return Reply{}, err
	}
	_ = conn.Close()
	return result, nil
}

// Target binds HTTP requests and WebSocket upgrades to one machine. The
// receiving daemon's credentials are added by that machine's supervisor.
type Target struct {
	Client Client
	ID     string
}

func (t Target) Dial(ctx context.Context, _, _ string) (net.Conn, error) {
	if !ValidID(t.ID) {
		return nil, errors.New("invalid mesh target")
	}
	_, conn, err := t.Client.open(ctx, Request{Op: "dial", Name: t.ID, Service: "api"})
	return conn, err
}

func (t Target) Transport() *http.Transport {
	return &http.Transport{DialContext: t.Dial, DisableKeepAlives: true}
}
