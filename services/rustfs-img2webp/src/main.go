package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"docker-component.local/rustfs-image-to-webp/go-pkg/env"
	"docker-component.local/rustfs-image-to-webp/go-pkg/queue"
	webpconv "docker-component.local/rustfs-image-to-webp/go-pkg/webp"
)

var (
	rustfsBucket   = env.String("RUSTFS_BUCKET", "images")
	rustfsHost     = env.String("RUSTFS_HOST", "http://rustfs:9000")
	rustfsAlias    = env.String("RUSTFS_ALIAS", "RUSTFS")
	rustfsUser     = env.String("RUSTFS_USER", "")
	rustfsPassword = env.String("RUSTFS_PASSWORD", "")
	queueDir       = env.String("QUEUE_DIR", "/data/img2webp-queue")
	quality        = env.Float32("WEBP_QUALITY", 75)
	mode           = env.Int("MODE", 0) // 0:upload xxx.webp, 1:replace origin with webp, 2:upload xxx.webp and delete origin
	reconnectDelay = 2 * time.Second
	retryInterval  = 5 * time.Second // 失败事件的重扫间隔
)

// rcPath 为容器内 rc CLI 路径。
const rcPath = "/usr/bin/rc"

func main() {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	// rc 通过 RC_HOST_<alias> 读取连接信息，alias 大写，凭证须按 URI 编码。
	ak := url.QueryEscape(rustfsUser)
	sk := url.QueryEscape(rustfsPassword)
	os.Setenv("RC_HOST_"+rustfsAlias, "http://"+ak+":"+sk+"@"+strings.TrimPrefix(rustfsHost, "http://"))

	q, err := queue.New(queueDir)
	if err != nil {
		log.Fatalf("init queue failed: %v", err)
	}

	// 事件源只负责可靠落盘；worker 独立消费，二者通过 wake 解耦。
	wake := make(chan struct{}, 1)
	go watchNotifications(ctx, q, wake)
	go runWorker(ctx, q, wake)

	signals := make(chan os.Signal, 1)
	signal.Notify(signals, os.Kill, os.Interrupt, syscall.SIGINT, syscall.SIGTERM)
	<-signals
	log.Println("退出程序")
	cancel()
	time.Sleep(2 * time.Second)
}

// --- rc watch 事件结构（只取需要的字段）---
type watchEvent struct {
	Type   string `json:"type"`
	Status string `json:"status"`
	Data   struct {
		Event struct {
			Name string `json:"event_name"`
			Key  string `json:"key"`
		} `json:"event"`
	} `json:"data"`
}

// supportedSuffixes 定义触发生成 webp 的原图后缀，
// 同时避免生成的 xxx.webp 再次触发处理。
var supportedSuffixes = []string{".jpg", ".jpeg", ".jfif", ".png"}

func isSupportedKey(key string) bool {
	lower := strings.ToLower(key)
	for _, suffix := range supportedSuffixes {
		if strings.HasSuffix(lower, suffix) {
			return true
		}
	}
	return false
}

// signalWake 非阻塞唤醒 worker，避免事件源被消费速度拖慢。
func signalWake(wake chan<- struct{}) {
	select {
	case wake <- struct{}{}:
	default:
	}
}

// watchNotifications 启动 rc watch 子进程，解析 stdout 的 watch_event JSON 取 key，
// 并可靠落盘到队列。rc watch 内置心跳与断线重连；进程异常退出时此处再拉起。
func watchNotifications(ctx context.Context, q *queue.Queue, wake chan<- struct{}) {
	for {
		select {
		case <-ctx.Done():
			return
		default:
		}

		cmd := exec.CommandContext(ctx, rcPath,
			"watch", rustfsAlias+"/"+rustfsBucket,
			"--event", "put", "--json")
		stdout, err := cmd.StdoutPipe()
		if err != nil {
			log.Println("watch StdoutPipe failed:", err)
			time.Sleep(reconnectDelay)
			continue
		}
		cmd.Stderr = os.Stderr
		if err := cmd.Start(); err != nil {
			log.Println("watch start failed:", err)
			time.Sleep(reconnectDelay)
			continue
		}
		log.Println("rc watch started")

		scanner := bufio.NewScanner(stdout)
		scanner.Buffer(make([]byte, 64*1024), 1024*1024)
		for scanner.Scan() {
			var ev watchEvent
			if err := json.Unmarshal(scanner.Bytes(), &ev); err != nil {
				continue
			}
			if ev.Type != "watch_event" || ev.Status != "success" {
				continue
			}
			if ev.Data.Event.Name != "s3:ObjectCreated:Put" {
				continue
			}
			key, _ := url.QueryUnescape(ev.Data.Event.Key)
			if !isSupportedKey(key) {
				continue
			}
			if err := q.Enqueue(queue.Event{Key: key}); err != nil {
				log.Println("enqueue failed:", err)
				continue
			}
			signalWake(wake)
		}
		cmd.Wait()
		log.Println("rc watch exited, restarting in", reconnectDelay.String())
		time.Sleep(reconnectDelay)
	}
}

// runWorker 顺序消费队列：新事件唤醒或定时重扫（兜底失败重试与启动回放）。
func runWorker(ctx context.Context, q *queue.Queue, wake <-chan struct{}) {
	ticker := time.NewTicker(retryInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-wake:
		case <-ticker.C:
		}
		drain(ctx, q, handleImage)
	}
}

// drain 按入队顺序处理当前所有待处理事件。
// 成功则 ack（删除事件文件）；失败则保留，下一次重扫或重启回放时重试。
func drain(ctx context.Context, q *queue.Queue, handle func(context.Context, string) error) {
	paths, err := q.List()
	if err != nil {
		log.Println("list queue failed:", err)
		return
	}
	for _, path := range paths {
		if ctx.Err() != nil {
			return
		}
		ev, err := queue.Read(path)
		if err != nil {
			// 损坏文件无法回放，丢弃以免永久阻塞后续事件。
			log.Println("bad queue file, drop:", path, err)
			queue.Ack(path)
			continue
		}
		if !isSupportedKey(ev.Key) {
			// 非图片后缀直接丢弃，不下载、不重试。
			log.Println("unsupported key, drop:", ev.Key)
			if err := queue.Ack(path); err != nil {
				log.Println("ack failed:", path, err)
			}
			continue
		}
		if err := handle(ctx, ev.Key); err != nil {
			log.Println("handle failed, keep for retry:", ev.Key, err)
			continue
		}
		if err := queue.Ack(path); err != nil {
			log.Println("ack failed:", path, err)
		} else {
			log.Println("webp done:", ev.Key)
		}
	}
}

// objectPath 组装 rc 使用的 ALIAS/BUCKET/KEY 路径。
func objectPath(key string) string {
	return rustfsAlias + "/" + rustfsBucket + "/" + key
}

// rcCat 下载对象内容到内存（rc cat 的 stdout 为纯对象数据）。
func rcCat(ctx context.Context, key string) ([]byte, error) {
	cmd := exec.CommandContext(ctx, rcPath, "cat", objectPath(key))
	var out, errBuf bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &errBuf
	if err := cmd.Run(); err != nil {
		return nil, errors.New(strings.TrimSpace(errBuf.String()))
	}
	return out.Bytes(), nil
}

// rcPipe 从 stdin 上传对象，可指定 content-type。
func rcPipe(ctx context.Context, key string, data []byte, contentType string) error {
	cmd := exec.CommandContext(ctx, rcPath, "pipe", "--content-type", contentType, objectPath(key))
	cmd.Stdin = bytes.NewReader(data)
	var errBuf bytes.Buffer
	cmd.Stderr = &errBuf
	if err := cmd.Run(); err != nil {
		return errors.New(strings.TrimSpace(errBuf.String()))
	}
	return nil
}

// rcRm 删除对象（mode 2）。
func rcRm(ctx context.Context, key string) error {
	cmd := exec.CommandContext(ctx, rcPath, "rm", objectPath(key))
	var errBuf bytes.Buffer
	cmd.Stderr = &errBuf
	return cmd.Run()
}

// handleImage 编排：下载原图 -> 调用 webp 包编码 -> 按 mode 回写/替换/删除。
func handleImage(ctx context.Context, key string) error {
	data, err := rcCat(ctx, key)
	if err != nil {
		return err
	}
	contentType := webpconv.DetectContentType(data[:min(32, len(data))])
	webpData, err := webpconv.Encode(bytes.NewReader(data), contentType, quality)
	if err != nil {
		return err
	}
	webpName := strings.Split(key, ".")[0] + ".webp"
	switch mode {
	case 0:
		return rcPipe(ctx, webpName, webpData, "image/webp")
	case 1:
		return rcPipe(ctx, key, webpData, "image/webp")
	case 2:
		if err := rcPipe(ctx, webpName, webpData, "image/webp"); err != nil {
			return err
		}
		return rcRm(ctx, key)
	}
	return nil
}

func min(a, b int) int {
	if a < b {
		return a
	}
	return b
}
