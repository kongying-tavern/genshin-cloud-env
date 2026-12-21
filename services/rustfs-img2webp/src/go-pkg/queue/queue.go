// Package queue 提供一个基于本地文件系统的持久化 FIFO 队列。
//
// 每条事件落为一个独立文件：先写临时文件再原子 rename 为最终后缀，
// 保证消费者只会看到完整写入的事件。处理成功由消费者删除文件，
// 处理失败则保留，进程重启后可回放，从而弥补内存 channel 在空窗期丢事件的缺陷。
package queue

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const (
	pendingSuffix = ".json" // 已完成落盘、可被消费
	tempSuffix    = ".tmp"  // 写入中的临时文件，消费者忽略
)

// Event 是队列中存储的事件负载。
type Event struct {
	Key string `json:"key"`
}

// Queue 是目录形式的文件队列。
type Queue struct {
	dir string
}

// New 打开（必要时创建）队列目录。
func New(dir string) (*Queue, error) {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, err
	}
	return &Queue{dir: dir}, nil
}

// Enqueue 将事件可靠落盘。返回后事件对消费者可见。
func (q *Queue) Enqueue(ev Event) error {
	payload, err := json.Marshal(ev)
	if err != nil {
		return err
	}

	// 纳秒时间戳前缀保证文件名按入队时间有序，随机串避免同一纳秒冲突。
	var b [8]byte
	if _, err := rand.Read(b[:]); err != nil {
		return err
	}
	name := fmt.Sprintf("%d-%s%s", time.Now().UnixNano(), hex.EncodeToString(b[:]), pendingSuffix)
	tmpName := strings.TrimSuffix(name, pendingSuffix) + tempSuffix

	tmpPath := filepath.Join(q.dir, tmpName)
	f, err := os.OpenFile(tmpPath, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o644)
	if err != nil {
		return err
	}
	if _, err := f.Write(payload); err != nil {
		f.Close()
		os.Remove(tmpPath)
		return err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		os.Remove(tmpPath)
		return err
	}
	if err := f.Close(); err != nil {
		os.Remove(tmpPath)
		return err
	}
	return os.Rename(tmpPath, filepath.Join(q.dir, name))
}

// List 按入队顺序返回所有待处理事件文件路径（只含完整落盘的 .json）。
func (q *Queue) List() ([]string, error) {
	entries, err := os.ReadDir(q.dir)
	if err != nil {
		return nil, err
	}
	var paths []string
	for _, e := range entries {
		if e.IsDir() || strings.HasSuffix(e.Name(), tempSuffix) || !strings.HasSuffix(e.Name(), pendingSuffix) {
			continue
		}
		paths = append(paths, filepath.Join(q.dir, e.Name()))
	}
	sort.Strings(paths)
	return paths, nil
}

// Read 读取一个事件文件。
func Read(path string) (Event, error) {
	var ev Event
	data, err := os.ReadFile(path)
	if err != nil {
		return ev, err
	}
	if err := json.Unmarshal(data, &ev); err != nil {
		return ev, err
	}
	return ev, nil
}

// Ack 删除已处理成功的事件文件。
func Ack(path string) error {
	return os.Remove(path)
}
