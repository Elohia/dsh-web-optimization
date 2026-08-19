# dsh-web-optimization —— 验证三个补丁是否已应用
# 用法：powershell -ExecutionPolicy Bypass -File scripts\verify.ps1

$target = 'F:\dsh-home\profiles\node_modules\@deepseek-ai\dsh-host-apiproxy\lib\index.js'
if (-not (Test-Path $target)) { Write-Host "ERROR: $target 不存在" -ForegroundColor Red; exit 1 }
$content = Get-Content $target -Raw -Encoding UTF8

$checks = @(
    @{ Name = '01 cachedSnapshot-first'; Marker = 'const cache = ctx.get("sessionProjectionCache");' },
    @{ Name = '02 write-on-miss';        Marker = 'void cache.write(session).catch(() => {});' },
    @{ Name = '03 cwd drive-root guard'; Marker = '/^[A-Za-z]:[\\/]$/.test(process.cwd())' }
)

$allOk = $true
foreach ($c in $checks) {
    if ($content.Contains($c.Marker)) { Write-Host "[ 已应用 ] $($c.Name)" -ForegroundColor Green }
    else { Write-Host "[未应用  ] $($c.Name)" -ForegroundColor Red; $allOk = $false }
}
if ($allOk) { Write-Host "`n三个补丁全部就位。" -ForegroundColor Green }
else { Write-Host "`n有补丁缺失，运行 scripts\apply.ps1。" -ForegroundColor Yellow }
