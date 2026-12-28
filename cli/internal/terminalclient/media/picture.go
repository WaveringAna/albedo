package media

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"image"
	"image/jpeg"
	"image/png"
	"math"

	"albedo/cli/internal/daemon"
)

// What a prompt's pictures may be. The daemon refuses a picture past any of
// these; one a person pastes is fitted down instead.
const (
	MaxImageBytes  = 5 * 1024 * 1024
	MaxImageEdge   = 16384
	MaxImagePixels = 40_000_000
)

// picture is an encoded picture with the format and size its header reports.
type picture struct {
	data          []byte
	format        string
	width, height int
}

func (p picture) mime() string {
	switch p.format {
	case "jpeg":
		return daemon.ImageJPEG
	case "webp":
		return daemon.ImageWEBP
	}
	return daemon.ImagePNG
}

// overLimits reports whether a prompt would refuse the picture as it is.
func (p picture) overLimits() bool {
	return len(p.data) > MaxImageBytes ||
		p.width > MaxImageEdge || p.height > MaxImageEdge ||
		p.width*p.height > MaxImagePixels
}

// AttachPicture validates a picture and, when a prompt would refuse it, fits
// it. An image already inside every limit keeps its bytes.
func AttachPicture(data []byte) (*daemon.ImageAttachment, error) {
	p, err := pictureShape(data)
	if err != nil {
		return nil, err
	}
	if p.overLimits() {
		if p, err = fitPicture(p); err != nil {
			return nil, err
		}
	}
	return &daemon.ImageAttachment{
		MimeType: p.mime(),
		Width:    p.width,
		Height:   p.height,
		Bytes:    len(p.data),
		Data:     base64.StdEncoding.EncodeToString(p.data),
	}, nil
}

// pictureShape reads a picture's format and dimensions from its header,
// webp included, which the standard library cannot decode. Its errors read as
// predicates: a caller names what it was handed.
func pictureShape(data []byte) (picture, error) {
	if len(data) > MaxClipBytes {
		return picture{}, fmt.Errorf("is over the %d MiB a paste may hold", MaxClipBytes>>20)
	}
	if shape, webp, err := webpShape(data); webp {
		if err != nil {
			return picture{}, fmt.Errorf("is invalid or incomplete: %w", err)
		}
		return shape, nil
	}
	cfg, format, err := image.DecodeConfig(bytes.NewReader(data))
	if err != nil {
		return picture{}, fmt.Errorf("is invalid or incomplete: %w", err)
	}
	if cfg.Width <= 0 || cfg.Height <= 0 {
		return picture{}, errors.New("is invalid or incomplete: no dimensions")
	}
	return picture{data: data, format: format, width: cfg.Width, height: cfg.Height}, nil
}

// webpShape measures a webp from its RIFF chunks the way albedo_image does,
// and reports whether the bytes are a webp at all.
func webpShape(data []byte) (picture, bool, error) {
	if len(data) < 12 || string(data[:4]) != "RIFF" || string(data[8:12]) != "WEBP" {
		return picture{}, false, nil
	}
	if size := int(binary.LittleEndian.Uint32(data[4:8])); size+8 != len(data) {
		return picture{}, true, errors.New("the RIFF size does not cover the file")
	}
	width, height, err := webpDims(data[12:])
	if err != nil {
		return picture{}, true, err
	}
	return picture{data: data, format: "webp", width: width, height: height}, true, nil
}

func webpDims(chunks []byte) (int, int, error) {
	for len(chunks) >= 8 {
		size := int(binary.LittleEndian.Uint32(chunks[4:8]))
		if size > len(chunks)-8 {
			return 0, 0, errors.New("a webp chunk runs past the file")
		}
		width, height, found, err := parseWebpChunkDims(string(chunks[:4]), chunks[8:8+size])
		if err != nil || found {
			return width, height, err
		}
		step := 8 + size + size%2
		if step > len(chunks) {
			break
		}
		chunks = chunks[step:]
	}
	return 0, 0, errors.New("no webp image header")
}

func parseWebpChunkDims(fourCC string, body []byte) (width, height int, found bool, err error) {
	switch fourCC {
	case "VP8X":
		if len(body) < 10 {
			return 0, 0, false, errors.New("the webp header is short")
		}
		width = int(body[4]) | int(body[5])<<8 | int(body[6])<<16
		height = int(body[7]) | int(body[8])<<8 | int(body[9])<<16
		return width + 1, height + 1, true, nil
	case "VP8L":
		if len(body) >= 5 && body[0] == 0x2f {
			bits := binary.LittleEndian.Uint32(body[1:5])
			return int(bits&0x3fff) + 1, int(bits>>14&0x3fff) + 1, true, nil
		}
	case "VP8 ":
		if len(body) >= 10 && body[3] == 0x9d && body[4] == 0x01 && body[5] == 0x2a {
			width = int(binary.LittleEndian.Uint16(body[6:8]) & 0x3fff)
			height = int(binary.LittleEndian.Uint16(body[8:10]) & 0x3fff)
			if width == 0 || height == 0 {
				return 0, 0, false, errors.New("the webp has no dimensions")
			}
			return width, height, true, nil
		}
	}
	return 0, 0, false, nil
}

// fitScale is the factor that brings a picture under the edge and pixel
// ceilings, never enlarging it.
func fitScale(width, height int) float64 {
	scale := 1.0
	if edge := max(width, height); edge > MaxImageEdge {
		scale = math.Min(scale, float64(MaxImageEdge)/float64(edge))
	}
	if area := width * height; area > MaxImagePixels {
		scale = math.Min(scale, math.Sqrt(float64(MaxImagePixels)/float64(area)))
	}
	return scale
}

// fittedSize is the size a picture is fitted to, under the edge and pixel
// ceilings, with its aspect kept.
func fittedSize(width, height int) (int, int) {
	scale := fitScale(width, height)
	fittedWidth := max(1, int(math.Round(float64(width)*scale)))
	fittedHeight := max(1, int(math.Round(float64(height)*scale)))
	// rounding the two sizes up can still leave the area just over its ceiling.
	if fittedWidth*fittedHeight > MaxImagePixels {
		shrink := math.Sqrt(float64(MaxImagePixels) / float64(fittedWidth*fittedHeight))
		fittedWidth = max(1, int(math.Floor(float64(fittedWidth)*shrink)))
		fittedHeight = max(1, int(math.Floor(float64(fittedHeight)*shrink)))
	}
	return fittedWidth, fittedHeight
}

// jpegQualities are the re-encodings tried in turn until one lands under the
// byte budget.
var jpegQualities = []int{90, 85, 80, 75, 70, 60, 50}

// fitPicture brings a picture under the edge and pixel ceilings, then encodes
// it under the byte budget: png keeps a screenshot lossless when it can, jpeg
// steps its quality when it cannot, and the dimensions shrink when neither fits.
func fitPicture(p picture) (picture, error) {
	if p.format == "webp" {
		return picture{}, fmt.Errorf(
			"is %dx%d, and webp cannot be re-encoded here; convert it to png or jpeg",
			p.width, p.height,
		)
	}
	src, _, err := image.Decode(bytes.NewReader(p.data))
	if err != nil {
		return picture{}, fmt.Errorf("is invalid or incomplete: %w", err)
	}
	width, height := fittedSize(p.width, p.height)
	for range 6 {
		fitted, ok, err := tryFitPictureAtSize(src, p, width, height)
		if err != nil {
			return picture{}, err
		}
		if ok {
			return fitted, nil
		}
		width, height = max(1, width*3/4), max(1, height*3/4)
	}
	return picture{}, fmt.Errorf(
		"cannot be fitted under the %d MiB a prompt holds",
		MaxImageBytes>>20,
	)
}

func tryFitPictureAtSize(src image.Image, original picture, width, height int) (picture, bool, error) {
	resized := width != original.width || height != original.height
	img := src
	if resized {
		img = resample(src, width, height)
	}
	// a png written back at its own size costs what it already does;
	// only a smaller canvas can bring it under the byte budget.
	if original.format == "png" && resized {
		data, err := encodePicture(img, "png", 0)
		if err != nil {
			return picture{}, false, err
		}
		if len(data) <= MaxImageBytes {
			return picture{data, "png", width, height}, true, nil
		}
	}
	for _, quality := range jpegQualities {
		data, err := encodePicture(img, "jpeg", quality)
		if err != nil {
			return picture{}, false, err
		}
		if len(data) <= MaxImageBytes {
			return picture{data, "jpeg", width, height}, true, nil
		}
	}
	return picture{}, false, nil
}

func encodePicture(img image.Image, format string, quality int) ([]byte, error) {
	var buf bytes.Buffer
	var err error
	if format == "png" {
		err = png.Encode(&buf, img)
	} else {
		err = jpeg.Encode(&buf, img, &jpeg.Options{Quality: quality})
	}
	if err != nil {
		return nil, fmt.Errorf("could not be encoded: %w", err)
	}
	return buf.Bytes(), nil
}
