# 构建阶段：alpine + musl，与 rustfs 运行镜像的 C 库一致，
# 使 CGO 编译的 webp 程序可直接在 rustfs 镜像运行。
FROM golang:1.21-alpine AS builder

RUN apk add --no-cache build-base

WORKDIR /data
COPY src/img2webp .

RUN go env -w GOPROXY=https://goproxy.cn,direct && \
    CGO_ENABLED=1 GOOS=linux GOARCH=amd64 go build -ldflags "-s -w"

# 运行阶段：复用 rustfs 镜像，自带 /usr/bin/rc 与 RC_HOST_* 访问能力。
FROM rustfs/rustfs:1.0.7 AS runner
WORKDIR /data
COPY --from=builder --chmod=755 /data/rustfs-image-to-webp ./rustfs-image-to-webp
ENTRYPOINT ["/data/rustfs-image-to-webp"]
