package main

import (
	"context"
	"errors"
	"testing"

	"docker-component.local/rustfs-image-to-webp/go-pkg/queue"
)

func newTestQueue(t *testing.T) *queue.Queue {
	t.Helper()
	q, err := queue.New(t.TempDir())
	if err != nil {
		t.Fatalf("new queue: %v", err)
	}
	return q
}

// TestDrainSkipsUnsupportedKeys 验证非图片后缀直接丢弃，不进入 handle。
func TestDrainSkipsUnsupportedKeys(t *testing.T) {
	q := newTestQueue(t)
	keys := []string{"photo.jpg", "note.txt", "clip.gif", "banner.webp"}
	for _, key := range keys {
		if err := q.Enqueue(queue.Event{Key: key}); err != nil {
			t.Fatalf("enqueue %q: %v", key, err)
		}
	}

	var handled []string
	drain(context.Background(), q, func(_ context.Context, key string) error {
		handled = append(handled, key)
		return nil
	})

	if len(handled) != 1 || handled[0] != "photo.jpg" {
		t.Fatalf("handled = %v, want [photo.jpg]", handled)
	}
	paths, err := q.List()
	if err != nil {
		t.Fatalf("list: %v", err)
	}
	if len(paths) != 0 {
		t.Fatalf("pending = %d, want 0", len(paths))
	}
}

// TestDrainKeepsFailedKeys 验证处理失败的事件保留，供下一次重扫重试。
func TestDrainKeepsFailedKeys(t *testing.T) {
	q := newTestQueue(t)
	if err := q.Enqueue(queue.Event{Key: "photo.png"}); err != nil {
		t.Fatalf("enqueue: %v", err)
	}

	calls := 0
	drain(context.Background(), q, func(_ context.Context, _ string) error {
		calls++
		return errors.New("boom")
	})

	if calls != 1 {
		t.Fatalf("handle calls = %d, want 1", calls)
	}
	paths, err := q.List()
	if err != nil {
		t.Fatalf("list: %v", err)
	}
	if len(paths) != 1 {
		t.Fatalf("pending = %d, want 1", len(paths))
	}
}
