#!/usr/bin/env pwsh

# 生成 OAuth2 JWT 密钥库（PKCS12 格式，文件名沿用 .jks）。
# 用本地 openssl 签自签名证书再导出，无需 JDK 或容器。
# 口令与输出路径默认读根目录 .env，也可用选项覆盖。

param(
  [Parameter(Position = 0)] [string] $Command = "",
  [string] $Output = "",
  [string] $Password = "",
  [string] $Alias = "oauth2",
  [int] $Validity = 3650,
  [int] $KeySize = 2048,
  [string] $DName = "CN=genshin-map-oauth2, O=kongying-tavern, C=CN",
  [string] $EnvFile = "",
  [switch] $Help
)

function Show-Help {
  @"
用法: oauth2-jks.ps1 <子命令> [选项]
      oauth2-jks.ps1 -Help

用本地 openssl 生成 OAuth2 JWT 密钥库（PKCS12，文件名沿用 .jks）。
不带参数或 -Help 显示本说明。

子命令:
  generate            生成密钥库
  remove              删除已存在的密钥库

选项:
  -Output <path>       输出文件，默认 <DATA_DIR>/api/secrets/oauth2.jks
  -Password <pass>     密钥库口令，默认读 .env 的 OAUTH2_JKS_PASSWORD
  -Alias <alias>       密钥别名，默认 oauth2
  -Validity <days>     有效期天数，默认 3650
  -KeySize <bits>      RSA 位数，默认 2048
  -DName <dn>          DN，默认 CN=genshin-map-oauth2, O=kongying-tavern, C=CN
  -EnvFile <path>      指定 .env（默认 <项目根>/.env）
  -Help                显示本说明

说明:
  必须显式传子命令，避免误运行。
  口令与 DATA_DIR 从 .env 读取，命令行不出现口令。
  已存在时拒绝覆盖；要重建先 remove 再 generate。
  生成在临时目录完成，成功后落到目标路径；失败不留半成品。
"@
}

function Die([string] $Message) {
  Write-Error "ERROR: $Message"
  exit 1
}

function Get-EnvValue([string] $Key) {
  $line = Get-Content -LiteralPath $EnvFile -ErrorAction SilentlyContinue |
    Where-Object { $_ -match "^$Key=" } | Select-Object -First 1
  if ($null -eq $line) { return "" }
  return ($line -replace "^$Key=", "").TrimEnd("`r")
}

# keytool 风格 DN（逗号分隔）转 openssl subj（斜杠分隔，每项以 / 开头）。
function Convert-ToSubj([string] $Dn) {
  $subj = ""
  foreach ($part in ($Dn -split ',')) {
    $item = $part.Trim()
    if ($item) { $subj += "/$item" }
  }
  return $subj
}

if ($Help -or $PSBoundParameters.Count -eq 0) {
  Show-Help
  exit 0
}

$Generate = ($Command -eq 'generate')
$Remove = ($Command -eq 'remove')
if (-not $Generate -and -not $Remove) {
  Write-Error "ERROR: 未知子命令: $Command"
  Show-Help
  exit 2
}

if ($Generate) {
  if ($Validity -le 0) { Die "-Validity 必须是正整数: $Validity" }
  if ($KeySize -le 0)  { Die "-KeySize 必须是正整数: $KeySize" }
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$projectRoot = Split-Path -Parent (Split-Path -Parent $scriptDir)
if (-not $EnvFile) { $EnvFile = Join-Path $projectRoot ".env" }
if (-not (Test-Path -LiteralPath $EnvFile)) { Die "env 文件不存在: $EnvFile" }

if (-not $Output) {
  $dataDir = Get-EnvValue "DATA_DIR"
  if (-not $dataDir) { Die "env 缺 DATA_DIR" }
  $dataDir = ($dataDir -replace '\\', '/') -replace '/+', '/'
  $dataDir = $dataDir.TrimEnd('/')
  $Output = "$dataDir/api/secrets/oauth2.jks"
}
$Output = ($Output -replace '\\', '/') -replace '/+', '/'

if ($Remove) {
  if (Test-Path -LiteralPath $Output) {
    Remove-Item -LiteralPath $Output -Force
    Write-Output "==> 已删除密钥库: $Output"
  } else {
    Write-Output "==> 密钥库不存在，无需删除: $Output"
  }
  exit 0
}

$openssl = Get-Command openssl -ErrorAction SilentlyContinue
if (-not $openssl) { Die "找不到 openssl，请先安装或加入 PATH" }

if (-not $Password) {
  $Password = Get-EnvValue "OAUTH2_JKS_PASSWORD"
}
if (-not $Password) {
  Die "缺少口令：在 .env 设置 OAUTH2_JKS_PASSWORD，或传 -Password <口令>"
}

if (Test-Path -LiteralPath $Output) {
  Die "输出文件已存在，拒绝覆盖: $Output"
}

$subj = Convert-ToSubj $DName
if (-not $subj) { Die "DN 无效: $DName" }

$tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("oauth2-jks-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
$keyPath = Join-Path $tmpDir "key.pem"
$certPath = Join-Path $tmpDir "cert.pem"
$jksPath = Join-Path $tmpDir "oauth2.jks"

try {
  Write-Output "==> 生成自签名证书（RSA $KeySize，有效期 $Validity 天）"
  $env:JKS_PASS = $Password
  & openssl req -x509 -newkey "rsa:$KeySize" `
    -keyout $keyPath -out $certPath `
    -days $Validity -passout env:JKS_PASS -subj $subj 2>$null
  if ($LASTEXITCODE -ne 0) { Die "openssl 生成证书失败" }

  Write-Output "==> 导出 PKCS12 密钥库（alias=$Alias）"
  & openssl pkcs12 -export `
    -inkey $keyPath -in $certPath `
    -name $Alias -out $jksPath `
    -passin env:JKS_PASS -passout env:JKS_PASS 2>$null
  if ($LASTEXITCODE -ne 0) { Die "openssl 导出密钥库失败" }

  $outDir = Split-Path -Parent $Output
  if ($outDir -and -not (Test-Path -LiteralPath $outDir)) {
    New-Item -ItemType Directory -Path $outDir -Force | Out-Null
  }
  Copy-Item -LiteralPath $jksPath -Destination $Output -Force

  Write-Output "==> 密钥库已生成: $Output"
  Write-Output "请妥善保存口令，确保 .env 的 OAUTH2_JKS_PASSWORD 与之相同，且不要提交 .env。"
}
finally {
  Remove-Item env:JKS_PASS -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
}
