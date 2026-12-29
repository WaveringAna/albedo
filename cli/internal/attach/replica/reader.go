// Package replica reads the read-only session copies other machines saved here.
package replica

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"slices"
	"strconv"

	"albedo/cli/internal/daemon"
	"albedo/cli/internal/daemon/protocol"
	"albedo/cli/internal/platform/mesh"
)

type replicaReader struct {
	conn     *daemon.Connection
	copy     protocol.MeshReplica
	pageBlob string
	rows     []protocol.HistoryEntry
}

// Turns reads up to turns whole turns that end before item end, newest last,
// and returns the first item it used. A next call with that item as end reads
// the turns before it; 0 means there are none. A negative end starts from the
// newest item. Copies without a count are read whole.
func Turns(ctx context.Context, conn *daemon.Connection, saved protocol.MeshReplica, end int64, turns int) ([]daemon.StreamEvent, int64, error) {
	reader := replicaReader{conn: conn, copy: saved}
	if end < 0 {
		end = 0
		if saved.Count != nil {
			end = *saved.Count
		}
	}
	var tail []daemon.ReplicaItem
	first := int64(0)
	for {
		start := max(0, end-32)
		items, err := reader.window(ctx, start, end)
		if err != nil {
			return nil, 0, err
		}
		for i, item := range slices.Backward(items) {
			tail = append(tail, item)
			first = start + int64(i)
			if item.Kind != "user" {
				continue
			}
			turns--
			if turns == 0 {
				break
			}
		}
		if start == 0 || turns == 0 {
			break
		}
		end = start
	}
	entries := make([]protocol.HistoryEntry, 0, len(tail))
	for _, item := range slices.Backward(tail) {
		row, err := reader.entry(ctx, item)
		if err != nil {
			return nil, 0, err
		}
		entries = append(entries, row)
	}
	events, err := daemon.ReplicaEvents(ctx, entries, reader.blob)
	return events, first, err
}

// Page is Turns as the history page a preview reads: older is empty for the
// newest turns, else the Older of the page after it.
func Page(ctx context.Context, conn *daemon.Connection, saved protocol.MeshReplica, older string, turns int) (*daemon.HistoryPage, error) {
	end := int64(-1)
	if older != "" {
		var err error
		if end, err = strconv.ParseInt(older, 10, 64); err != nil || end <= 0 {
			return nil, errors.New("invalid saved page")
		}
	}
	events, first, err := Turns(ctx, conn, saved, end, turns)
	if err != nil {
		return nil, err
	}
	page := &daemon.HistoryPage{Events: events}
	if first > 0 {
		page.Older = strconv.FormatInt(first, 10)
	}
	return page, nil
}

func (r *replicaReader) window(ctx context.Context, offset, end int64) ([]daemon.ReplicaItem, error) {
	start := offset
	var items []daemon.ReplicaItem
	for {
		page, err := daemon.ReadReplica(ctx, r.conn, r.copy, offset, nil)
		if err != nil {
			return nil, err
		}
		if page.Items == nil {
			return nil, errors.New("invalid replica items")
		}
		items = append(items, page.Items...)
		next := offset + int64(len(page.Items))
		if end > 0 && next >= end {
			return items[:end-start], nil
		}
		if page.Next == nil && end == 0 {
			return items, nil
		}
		if next <= offset || page.Next == nil || *page.Next != next {
			return nil, errors.New("invalid replica offset")
		}
		offset = next
	}
}

func (r *replicaReader) entry(ctx context.Context, item daemon.ReplicaItem) (protocol.HistoryEntry, error) {
	if item.PageBlob == "" {
		return item.HistoryEntry, nil
	}
	if item.PageBlob != r.pageBlob {
		data, err := r.blob(ctx, item.PageBlob)
		if err != nil {
			return protocol.HistoryEntry{}, err
		}
		r.rows = nil
		if err := json.Unmarshal(data, &r.rows); err != nil {
			return protocol.HistoryEntry{}, err
		}
		r.pageBlob = item.PageBlob
	}
	if item.Index == nil || *item.Index < 0 || *item.Index >= len(r.rows) {
		return protocol.HistoryEntry{}, errors.New("invalid replica page index")
	}
	row := r.rows[*item.Index]
	if row.ID != item.ID || row.Kind != item.Kind {
		return protocol.HistoryEntry{}, errors.New("invalid replica item")
	}
	return row, nil
}

func (r *replicaReader) blob(ctx context.Context, digest string) ([]byte, error) {
	if !mesh.ValidID(digest) {
		return nil, errors.New("invalid replica digest")
	}
	var data []byte
	for {
		page, err := daemon.ReadReplica(ctx, r.conn, r.copy, int64(len(data)), &digest)
		if err != nil {
			return nil, err
		}
		if page.Data == nil {
			return nil, errors.New("invalid replica data")
		}
		before := len(data)
		data, err = base64.StdEncoding.AppendDecode(data, []byte(*page.Data))
		if err != nil || len(data) > 32<<20 {
			return nil, errors.New("invalid replica blob")
		}
		if page.Next == nil {
			break
		}
		if len(data) == before || *page.Next != int64(len(data)) {
			return nil, errors.New("invalid replica byte offset")
		}
	}
	hash := sha256.Sum256(data)
	if hex.EncodeToString(hash[:]) != digest {
		return nil, errors.New("replica digest mismatch")
	}
	return data, nil
}
