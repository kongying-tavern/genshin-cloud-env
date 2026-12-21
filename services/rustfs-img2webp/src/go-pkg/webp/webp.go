// Package webp 提供图片到 WebP 的编码能力。
//
// 该包只负责“字节 in、webp 字节 out”，不感知对象存储、通知流程或 rc CLI，
// 与上层编排完全解耦，可独立测试与复用。
package webp

import (
	"errors"
	"image"
	"image/jpeg"
	"image/png"
	"io"
	"net/http"

	chaiwebp "github.com/chai2010/webp"
)

// SupportedContentTypes 是支持编码为 webp 的输入图片类型。
var SupportedContentTypes = map[string]bool{
	"image/jpeg": true,
	"image/png":  true,
}

// DetectContentType 从字节头部探测图片类型。
func DetectContentType(data []byte) string {
	return http.DetectContentType(data)
}

// Encode 将 jpeg/png 图片编码为 webp。
// 不支持的类型或解码失败时返回错误。
func Encode(r io.Reader, contentType string, quality float32) ([]byte, error) {
	var img image.Image
	var err error
	switch contentType {
	case "image/jpeg":
		img, err = jpeg.Decode(r)
	case "image/png":
		img, err = png.Decode(r)
	default:
		return nil, errors.New("not supported image type. support image/jpeg,image/png")
	}
	if img == nil || err != nil {
		return nil, err
	}
	return chaiwebp.EncodeRGBA(img, quality)
}
