// Package meshgateway forwards authenticated web requests to paired machines.
package meshgateway

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httputil"
	"net/url"
	"strings"
	"time"

	"albedo/cli/internal/platform/config"
	"albedo/cli/internal/platform/mesh"
)

type errorWriter func(http.ResponseWriter, int, string, string)

// Forward receives a canonical path without the /api prefix after webui checks access.
func Forward(w http.ResponseWriter, r *http.Request, path string, writeError errorWriter) {
	client := mesh.Client{Home: config.HomeDir()}
	if path == "/mesh/machines" && r.Method == http.MethodGet {
		machineIndex(w, r, client, writeError)
		return
	}
	suffix, ok := strings.CutPrefix(path, "/mesh/homes/")
	id, route, _ := strings.Cut(suffix, "/")
	if !ok || !mesh.ValidID(id) {
		http.NotFound(w, r)
		return
	}
	if !peerAPI(r, route) {
		http.NotFound(w, r)
		return
	}
	target := mesh.Target{Client: client, ID: id}
	proxy := httputil.ReverseProxy{
		Transport: target.Transport(), FlushInterval: -1,
		Rewrite: func(pr *httputil.ProxyRequest) {
			out := pr.Out
			out.URL = &url.URL{Scheme: "http", Host: "mesh.invalid", Path: "/" + route, RawQuery: out.URL.RawQuery}
			out.Host = out.URL.Host
			out.Header = onlyHeaders(out.Header, peerRequestHeaders)
			out.Trailer = nil
		},
		ModifyResponse: func(response *http.Response) error {
			response.Header = onlyHeaders(response.Header, peerResponseHeaders)
			response.Header.Set("Content-Security-Policy", "sandbox; default-src 'none'")
			response.Header.Set("X-Content-Type-Options", "nosniff")
			response.Trailer = nil
			return nil
		},
		ErrorHandler: func(w http.ResponseWriter, _ *http.Request, _ error) {
			writeError(w, http.StatusBadGateway, "mesh_unavailable", "the selected machine did not answer")
		},
	}
	proxy.ServeHTTP(w, r)
}

func machineIndex(w http.ResponseWriter, r *http.Request, client mesh.Client, writeError errorWriter) {
	enabled, err := client.Enabled()
	index := mesh.Index{OK: true, Peers: []mesh.Peer{}}
	if enabled {
		ctx, cancel := context.WithTimeout(r.Context(), 3*time.Second)
		defer cancel()
		var reply mesh.Reply
		reply, err = client.Call(ctx, mesh.Request{Op: "machines"})
		index = reply.Index
	}
	if err != nil {
		writeError(w, http.StatusServiceUnavailable, "mesh_unavailable", "the local mesh service is unavailable")
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	if err = json.NewEncoder(w).Encode(index); err != nil {
		return
	}
}

func streamRoute(route string) bool {
	if route == "events" {
		return true
	}
	if id, ok := strings.CutPrefix(route, "terminals/"); ok {
		return id != "" && !strings.Contains(id, "/")
	}
	if view, ok := strings.CutPrefix(route, "extensions/browser/view/"); ok {
		session, browser, _ := strings.Cut(view, "/")
		return session != "" && browser != "" && !strings.Contains(browser, "/")
	}
	return false
}

// Never proxy the gateway itself, daemon management or pairing endpoints.
func serverRoute(method, route string) bool {
	switch route {
	case "server", "server/mesh/replicas":
		return method == http.MethodGet
	case "server/mesh/handoff":
		return method == http.MethodPost
	}
	if session, ok := strings.CutPrefix(route, "server/mesh/replication/"); ok {
		return method == http.MethodPut && session != "" && !strings.Contains(session, "/")
	}
	if path, ok := strings.CutPrefix(route, "server/mesh/replicas/"); ok && method == http.MethodGet {
		owner, session, _ := strings.Cut(path, "/")
		return mesh.ValidID(owner) && session != "" && !strings.Contains(session, "/")
	}
	return false
}

func peerAPI(r *http.Request, route string) bool {
	if upgrade := r.Header.Get("Upgrade"); upgrade != "" {
		if r.Method != http.MethodGet || !strings.EqualFold(upgrade, "websocket") {
			return false
		}
		return streamRoute(route)
	}
	switch r.Method {
	case http.MethodGet, http.MethodHead, http.MethodPost, http.MethodPut, http.MethodPatch, http.MethodDelete:
	default:
		return false
	}
	group, _, _ := strings.Cut(route, "/")
	switch group {
	case "server":
		return serverRoute(r.Method, route)
	case "agent-enquiries", "auth", "extensions", "hosts", "mail", "models", "sessions",
		"settings", "stats", "storage", "terminals", "transfers", "usage", "workspaces", "wrapped":
		return true
	}
	return false
}

var peerRequestHeaders = []string{
	"Accept", "Accept-Encoding", "Content-Type", "Content-Encoding",
	"If-Match", "If-None-Match", "If-Range", "Range", "Albedo-Attachment-Token",
	"Connection", "Upgrade", "Sec-WebSocket-Key", "Sec-WebSocket-Version",
	"Sec-WebSocket-Extensions", "Sec-WebSocket-Protocol",
}

var peerResponseHeaders = []string{
	"Content-Type", "Content-Length", "Content-Encoding", "Content-Disposition",
	"Content-Range", "Accept-Ranges", "ETag", "Cache-Control", "Retry-After",
	"Connection", "Upgrade", "Sec-WebSocket-Accept", "Sec-WebSocket-Extensions", "Sec-WebSocket-Protocol",
}

func onlyHeaders(from http.Header, names []string) http.Header {
	h := make(http.Header)
	for _, name := range names {
		if values := from.Values(name); values != nil {
			h[http.CanonicalHeaderKey(name)] = values
		}
	}
	return h
}
