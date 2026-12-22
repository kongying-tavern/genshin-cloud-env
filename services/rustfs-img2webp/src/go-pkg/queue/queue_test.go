package queue

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestEnqueueListReadAck(t *testing.T) {
	dir := t.TempDir()
	q, err := New(dir)
	if err != nil {
		t.Fatal(err)
	}

	keys := []string{"a.jpg", "b.png", "c.jpeg"}
	for _, k := range keys {
		if err := q.Enqueue(Event{Key: k}); err != nil {
			t.Fatalf("enqueue %s: %v", k, err)
		}
		time.Sleep(time.Millisecond) // 确保纳秒时间戳有序
	}

	paths, err := q.List()
	if err != nil {
		t.Fatal(err)
	}
	if len(paths) != len(keys) {
		t.Fatalf("want %d events, got %d", len(keys), len(paths))
	}
	for i, p := range paths {
		ev, err := Read(p)
		if err != nil {
			t.Fatalf("read %s: %v", p, err)
		}
		if ev.Key != keys[i] {
			t.Fatalf("event %d: want %s, got %s", i, keys[i], ev.Key)
		}
	}

	// 消费一个后应只剩其余，且顺序保持。
	if err := Ack(paths[0]); err != nil {
		t.Fatal(err)
	}
	paths, _ = q.List()
	if len(paths) != 2 {
		t.Fatalf("after ack want 2, got %d", len(paths))
	}
	ev, _ := Read(paths[0])
	if ev.Key != "b.png" {
		t.Fatalf("after ack first want b.png, got %s", ev.Key)
	}
}

func TestListIgnoresTempFiles(t *testing.T) {
	dir := t.TempDir()
	q, _ := New(dir)
	if err := q.Enqueue(Event{Key: "ok.jpg"}); err != nil {
		t.Fatal(err)
	}
	// 模拟写入中的临时文件，不应被消费。
	os.WriteFile(filepath.Join(dir, "9999.tmp"), []byte(`{"key":"partial.jpg"}`), 0o644)

	paths, err := q.List()
	if err != nil {
		t.Fatal(err)
	}
	if len(paths) != 1 {
		t.Fatalf("want 1 pending event, got %d", len(paths))
	}
	ev, _ := Read(paths[0])
	if ev.Key != "ok.jpg" {
		t.Fatalf("want ok.jpg, got %s", ev.Key)
	}
}

func TestReplayAfterRestart(t *testing.T) {
	dir := t.TempDir()
	q1, _ := New(dir)
	if err := q1.Enqueue(Event{Key: "retry.jpg"}); err != nil {
		t.Fatal(err)
	}

	// 模拟进程重启：重新打开同一目录，事件仍在。
	q2, _ := New(dir)
	paths, err := q2.List()
	if err != nil {
		t.Fatal(err)
	}
	if len(paths) != 1 {
		t.Fatalf("after restart want 1 event, got %d", len(paths))
	}
	ev, _ := Read(paths[0])
	if ev.Key != "retry.jpg" {
		t.Fatalf("want retry.jpg, got %s", ev.Key)
	}
}
