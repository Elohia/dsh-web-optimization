# dsh-web-optimization —— 一键应用补丁到生效副本
# 目标文件：F:\dsh-home\profiles\node_modules\@deepseek-ai\dsh-host-apiproxy\lib\index.js
# 用法：powershell -ExecutionPolicy Bypass -File scripts\apply.ps1
# 说明：补丁是字符串精确替换；已应用过的补丁会自动跳过（幂等）。

$ErrorActionPreference = 'Stop'
$target = 'F:\dsh-home\profiles\node_modules\@deepseek-ai\dsh-host-apiproxy\lib\index.js'

if (-not (Test-Path $target)) {
    Write-Host "ERROR: target not found: $target" -ForegroundColor Red
    exit 1
}

$content = Get-Content $target -Raw -Encoding UTF8

$patches = @(
    @{
        Name = '01 列表投影优先读持久化缓存 (cachedSnapshot-first)'
        Old  = "const block = session !== void 0 ? ctx.get(`"sessionProjections`")?.snapshot(session) : ctx.get(`"sessionProjectionCache`")?.cachedSnapshot(meta);"
        New  = "const cache = ctx.get(`"sessionProjectionCache`");`r`n`t\tconst block = cache?.cachedSnapshot(meta) ?? (session !== void 0 ? ctx.get(`"sessionProjections`")?.snapshot(session) : void 0);"
    },
    @{
        Name = '02 缓存未命中写回自愈 (write-on-miss)'
        Old  = "const cache = ctx.get(`"sessionProjectionCache`");`r`n`t\tconst block = cache?.cachedSnapshot(meta) ?? (session !== void 0 ? ctx.get(`"sessionProjections`")?.snapshot(session) : void 0);"
        New  = "const cache = ctx.get(`"sessionProjectionCache`");`r`n`t\tconst cached = cache?.cachedSnapshot(meta);`r`n`t\tlet block = cached;`r`n`t\tif (cached === void 0) {`r`n`t\t\tblock = session !== void 0 ? ctx.get(`"sessionProjections`")?.snapshot(session) : void 0;`r`n`t\t\tif (session !== void 0 && cache !== void 0) void cache.write(session).catch(() => {});`r`n`t\t}"
    },
    @{
        Name = '03 cwd 盘符根保护 (drive-root guard)'
        Old  = "cwd: process.cwd(),"
        New  = "cwd: (/^[A-Za-z]:[\\/]$/.test(process.cwd()) ? process.env.DSH_HOME ?? process.cwd() : process.cwd()),"
    }
)

$changed = $false
foreach ($p in $patches) {
    if ($content.Contains($p.New)) {
        Write-Host "[skip] $($p.Name) —— 已应用" -ForegroundColor DarkGray
        continue
    }
    if (-not $content.Contains($p.Old)) {
        Write-Host "[FAIL] $($p.Name) —— 未找到原文（版本可能已变，请人工核对）" -ForegroundColor Red
        continue
    }
    $content = $content.Replace($p.Old, $p.New)
    Write-Host "[ OK ] $($p.Name)" -ForegroundColor Green
    $changed = $true
}

if ($changed) {
    Set-Content $target -Value $content -Encoding UTF8 -NoNewline
    Write-Host "`n已写入。语法校验："
    node --check $target
    if ($LASTEXITCODE -eq 0) { Write-Host "语法 OK。重启 dsh web 生效。" -ForegroundColor Green }
    else { Write-Host "语法错误！请检查。" -ForegroundColor Red }
} else {
    Write-Host "`n无改动（全部已应用或全部失败）。"
}
