// Package media validates and fits attachments for a prompt.
package media

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"io"
	"os"
	"path/filepath"

	"albedo/cli/internal/daemon"
)

// MaxClipBytes matches the daemon's max_clip_bytes. A picture is read up to
// this too, then fitted to what a prompt holds.
const MaxClipBytes = 20 * 1024 * 1024

// ReadFile reads an image or supported clip from an explicit user path.
func ReadFile(path string) (*daemon.ImageAttachment, error) {
	//nolint:gosec // G304: path is an explicit user-supplied or clipboard-pasted media file.
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer func() { _ = file.Close() }()
	data, err := io.ReadAll(io.LimitReader(file, MaxClipBytes+1))
	if err != nil {
		return nil, err
	}
	name := filepath.Base(path)
	if len(data) > MaxClipBytes {
		return nil, fmt.Errorf("%s is over the %d MiB a clip may hold", name, MaxClipBytes>>20)
	}
	if mime := clipType(data); mime != "" {
		return &daemon.ImageAttachment{
			MimeType: mime,
			Bytes:    len(data),
			Data:     base64.StdEncoding.EncodeToString(data),
		}, nil
	}
	if _, shapeErr := pictureShape(data); shapeErr != nil {
		return nil, fmt.Errorf("%s is not a picture or clip albedo reads", name)
	}
	img, err := AttachPicture(data)
	if err != nil {
		return nil, fmt.Errorf("%s %w", name, err)
	}
	return img, nil
}

// mirrors albedo_image/clip.gleam. change both together.
func clipType(data []byte) string {
	if mime, matched := containerClipType(data); matched {
		return mime
	}
	return mpegFrameClipType(data)
}

func containerClipType(data []byte) (string, bool) {
	switch {
	case len(data) >= 12 && string(data[:4]) == "RIFF" && string(data[8:12]) == "WAVE":
		return "audio/wav", true
	case bytes.HasPrefix(data, []byte("fLaC")):
		return "audio/flac", true
	case bytes.HasPrefix(data, []byte("OggS")):
		return "audio/ogg", true
	case len(data) >= 12 && string(data[4:8]) == "ftyp":
		switch string(data[8:12]) {
		case "M4A ", "M4B ":
			return "audio/mp4", true
		case "qt  ":
			return "", true
		}
		return "video/mp4", true
	case bytes.HasPrefix(data, []byte{0x1a, 0x45, 0xdf, 0xa3}):
		return "video/webm", true
	}
	return "", false
}

func mpegFrameClipType(data []byte) string {
	at := skipID3(data)
	if at+2 > len(data) || data[at] != 0xff || data[at+1]&0xe0 != 0xe0 {
		return ""
	}
	version, layer := (data[at+1]>>3)&3, (data[at+1]>>1)&3
	switch {
	case layer == 0 && (version == 2 || version == 3):
		return "audio/aac"
	case layer == 1 && version != 1:
		return "audio/mpeg"
	}
	return ""
}

func skipID3(data []byte) int {
	if len(data) < 10 || string(data[:3]) != "ID3" || (data[6]|data[7]|data[8]|data[9])&0x80 != 0 {
		return 0
	}
	size := int(data[6])<<21 | int(data[7])<<14 | int(data[8])<<7 | int(data[9])
	if data[5]&0x10 != 0 {
		size += 10
	}
	return min(10+size, len(data))
}
