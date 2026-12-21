#!/usr/bin/env pwsh

# RustFS RC 鉴权测试脚本

param(
    [Parameter(Mandatory = $true)]
    [string]$AccessKey,

    [Parameter(Mandatory = $true)]
    [string]$SecretKey,

    [Parameter(Mandatory = $true)]
    [int]$RustfsPort,

    [Parameter(Mandatory = $false)]
    [string]$AliasName = "TEST"
)

$ErrorActionPreference = "Stop"
$AliasName = $AliasName.ToUpperInvariant()

$encodedAccessKey = [uri]::EscapeDataString($AccessKey)
$encodedSecretKey = [uri]::EscapeDataString($SecretKey)
$internalUrl = "http://host.docker.internal:$RustfsPort"
$connection = "http://${encodedAccessKey}:${encodedSecretKey}@host.docker.internal:$RustfsPort"

Write-Host "RustFS RC 鉴权测试"
Write-Host "RustFS Port: $RustfsPort"
Write-Host "Internal URL: $internalUrl"
Write-Host "Access Key: $AccessKey"
Write-Host "Secret Key: ***"
Write-Host "Alias Name: $AliasName"

try {
    docker --version | Out-Null
}
catch {
    Write-Host "Docker 未安装或不可用" -ForegroundColor Red
    exit 1
}

try {
    Write-Host "正在验证别名与鉴权..."
    $result = docker run --rm --entrypoint rc `
        -e "RC_HOST_${AliasName}=$connection" `
        rustfs/rustfs:1.0.7 bucket list "$AliasName" 2>&1
    $exitCode = $LASTEXITCODE

    if ($exitCode -eq 0) {
        Write-Host "鉴权成功，可以正常访问 RustFS" -ForegroundColor Green
        if ($result) {
            Write-Host "存储桶列表:"
            Write-Host $result
        }
        else {
            Write-Host "无存储桶 (空)"
        }
        exit 0
    }

    Write-Host "鉴权失败" -ForegroundColor Red
    Write-Host $result

    if ($result -match "403" -or $result -match "Forbidden" -or $result -match "AccessDenied") {
        Write-Host "错误类型：访问被拒绝，检查 AccessKey 与 SecretKey" -ForegroundColor Yellow
    }
    elseif ($result -match "401" -or $result -match "Unauthorized" -or $result -match "InvalidAccessKeyId" -or $result -match "SignatureDoesNotMatch") {
        Write-Host "错误类型：未授权，检查凭证与签名" -ForegroundColor Yellow
    }
    elseif ($result -match "network_error" -or $result -match "connection refused" -or $result -match "timeout") {
        Write-Host "错误类型：连接失败，检查端口映射与网络可达性" -ForegroundColor Yellow
    }
    else {
        Write-Host "错误类型：未知错误" -ForegroundColor Yellow
    }

    exit 1
}
catch {
    Write-Host "执行出错: $_" -ForegroundColor Red
    exit 1
}
