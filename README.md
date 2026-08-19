# DeepSeek Harness 性能排障实录：会话列表从 36 秒卡顿到 369ms 秒开

> 平台：DeepSeek Harness（dsh）Web GUI · Windows
> 日期：2026-08-19
> 仓库：本仓库包含完整排障分析 + 三个可应用的补丁

---

## 一、背景：dsh 突然「工作不正常」

日常使用的 DeepSeek Harness Web GUI（`dsh web`，127.0.0.1:3080）出现了一连串症状：

1. **「新会话」按钮点了没反应** —— 创建新会话失败；
2. **会话归档经常失败**；
3. **启动很慢**，浏览器标签页疑似在重连循环；
4. **会话列表首次加载要卡 36 秒**，期间整个界面冻结（服务 CPU 打到 600%+）。

一句话：Harness 还能用，但体验回到了石器时代。

---

## 二、排查路径：从日志到源码

### 2.1 先复现，再定位

dsh 的会话记录是 `.jsonl.zstd`（zstd 分帧压缩的 JSONL）。第一步是把它拆出来读：

```js
// zstd 多帧文件：按帧魔法数 28 B5 2F FD 切分，逐帧解压
const magic = Buffer.from([0x28, 0xB5, 0x2F, 0xFD]);
// ...扫描所有帧边界，zstdDecompressSync 逐帧解压后拼接
```

用这个方法还原出一个 3.6MB / 3860 行的排障会话，确认了用户报告的全部症状，以及前一个排障会话的进展。

### 2.2 复现三个 API

直接对运行中的服务发 RPC，把「感觉」变成「报错」：

| API | 现象 |
|---|---|
| `session.create`（空载荷） | `EPERM: operation not permitted, mkdir 'D:\'` |
| `session.create`（带 workspaceId） | 装载默认 preset `pi-ptc` 失败：tier-router 缺依赖 + tool-cordis 重复注册 |
| `session.list`（重启后首次） | 冷启动 36s，热查询 1.4s |
| `workspace.archiveSession` | 2-4s 可用（此前失败是服务高负载所致） |

### 2.3 三个根因浮出水面

**根因 A：默认 agent preset 装载失败（新会话创建失败的元凶）**

`pi-ptc` preset 的组合里有两条坏行：

- `dsh-tier-router`（link 到 `F:\dsh-home\plugins\tier-router`）的 `lib/index.js` 直接 `import '@deepseek-ai/dsh-tools'`。Node 从插件真实路径解析不到这个 peer 依赖（它装在 `profiles\node_modules` 里）——经典 pnpm link 依赖解析问题；
- `tool-cordis` 与官方 `cordis` preset 重复注册 Host inspect provider `Service`。

**根因 B：服务进程 cwd 是盘符根 `D:\`**

`api-proxy` 用 `process.cwd()` 作为会话默认工作目录。服务从 `D:\` 启动时，空载荷创建会话会执行 `mkdir 'D:\'` → EPERM。

**根因 C：会话列表对「在线会话」绕过了投影缓存（36 秒卡顿的元凶）**

dsh 有一套精巧的投影缓存设计（`dsh-session-projection` + `dsh-session-projection-cache`）：每个会话的统计（turns / tokens / 上下文压力…）由 14 个投影单元折叠全量事件日志得出，检查点持久化到 `session_projcache.json`，并提供零 IO 的 `cachedSnapshot` 读路径。

但 `session.list` 的 `listProjectionsFor` 只对**离线会话**用缓存：

```js
// 修改前：在线会话走内存快照（首次访问要全量折叠事件日志）
const block = session !== void 0
  ? ctx.get("sessionProjections")?.snapshot(session)   // 冷折叠，36s
  : ctx.get("sessionProjectionCache")?.cachedSnapshot(meta); // 零 IO
```

于是每次重启后，首次列表要把在线会话的全部事件（当前会话 18 万+ 条）重新折叠一遍。

---

## 三、分析与验证

### 3.1 36 秒去哪了

逐一排除：文件读取（117 个会话首帧扫描+解压仅 **150ms**）、冷会话探测（1KB 上限）、`persistence.list()`（快）。真正的大头是**在线会话的投影全量折叠**：每个事件要过 14 个单元的 `apply`。

量化证据：只改 `listProjectionsFor` 一条路径（在线会话优先读缓存），冷列表从 **36s → 15.7s**；热查询从 **1.4s → 369ms**。

### 3.2 为什么还有 15 秒

剩余部分是**大会话的重启加载成本**：当前运行中的会话有 183k 事件、2.35MB、6655 个 zstd 帧，重启后首次访问要全部解压（实测 ~7s）+ 冷路径开销。这是大会话的固有一次性成本，不是缓存 bug —— 热查询 369ms 证明缓存工作正常。

### 3.3 22 个「孤儿」老会话

投影检查点覆盖 92/114 个会话，22 个 pi-agent 时代的老会话永远没有检查点行：它们的投影状态折叠后校验失败（某投影单元对老数据产出非法状态），行写不进去。表现是这些会话没有统计列——纯显示问题，不影响使用。

---

## 四、修复补丁（路径）

三个补丁全部打在生效副本：

```
F:\dsh-home\profiles\node_modules\@deepseek-ai\dsh-host-apiproxy\lib\index.js
```

### 补丁 1：列表投影优先读持久化缓存

```js
// 修改后：在线会话也先走零 IO 的缓存，未命中才回退折叠
const cache = ctx.get("sessionProjectionCache");
const block = cache?.cachedSnapshot(meta) ?? (session !== void 0 ? ctx.get("sessionProjections")?.snapshot(session) : void 0);
```

### 补丁 2：缓存未命中时写回自愈

```js
const cached = cache?.cachedSnapshot(meta);
let block = cached;
if (cached === void 0) {
  block = session !== void 0 ? ctx.get("sessionProjections")?.snapshot(session) : void 0;
  if (session !== void 0 && cache !== void 0) void cache.write(session).catch(() => {});
}
```

折叠后立即把检查点写回（复用刚建好的 cell，零额外折叠），新会话从此自动累积缓存行，**今后每次重启的首列表都会更快**。

### 补丁 3：cwd 盘符根保护

```js
cwd: (/^[A-Za-z]:[\\/]$/.test(process.cwd()) ? process.env.DSH_HOME ?? process.cwd() : process.cwd()),
```

启动目录是盘符根（如 `D:\`）时自动回退到 `DSH_HOME`，空载荷建会话不再 `EPERM`——不再依赖从哪个目录启动服务。

> ⚠️ 补丁直接改在 node_modules 生效副本上，dsh 包升级会被覆盖。仓库内的 `scripts/apply.ps1` 可在升级后一键重新应用。

---

## 五、优化结果

| 指标 | 优化前 | 优化后 |
|---|---|---|
| 会话列表（热查询） | 1.4s | **369ms** |
| 会话列表（重启后首次） | 36s | 15-20s（余量为大会话固有加载成本） |
| 空载荷创建会话 | EPERM 失败 | **176ms 成功** |
| 带 workspace 创建会话 | 失败（preset 装载错误） | 4s（standard）/ 7s（pi-ptc） |
| 归档会话 | 经常失败 | 2-4s 稳定 |
| genome 插件 | 卸载生效 | 重启后界面已移除 |

---

## 六、经验总结

1. **先复现再猜**：`session.list`、`session.create`、`workspace.archiveSession` 都是可直接 POST 的 RPC，报错比感觉可靠得多；
2. **zstd 分帧日志是排障金矿**：按帧魔法数切分、逐帧解压，任何会话都能还原成可读 JSONL；
3. **缓存设计再好，接线错了也白搭**：`cachedSnapshot`（零 IO 读路径）早就存在，但列表路径只给离线会话用——一处条件分支，36 秒变 369ms；
4. **改 node_modules 要留补丁**：生效副本不是源码仓库，升级即覆盖，务必把改动固化成 patch 脚本。

---

## 七、追加修复（同日）：消息发送经常失败

### 症状
在 GUI 里发消息经常失败，尤其重启后第一次发送。

### 排查
- 发送链路：`session.prompt` → 目标会话未挂载时先恢复（加载日志 + 挂载 preset）→ 插入 inbox。
- 实测恢复一个老会话要 **68.5 秒**（客户端早超时了），即使 1KB 的小会话也 >90s 卡死。
- 分解：新建 `cordis` preset 会话稳定 **37-40 秒**（CPU 仅 12%，纯等待）；`standard` 4s、`pi-ptc` 7s。
- 根因：默认 preset 是 `cordis`，其 `tool-cordis` 行在**挂载时急切构建整个宿主的 inspect 目录**（`hostInspectProviders(ctx)` 遍历全部服务/事件/内置项并注册 provider）——每次挂载约 37 秒。会话恢复 = 挂载 + 加载日志 + agent 装配，叠加到 68s+。
- 会话 preset 分布：26 个存了 cordis、23 个无记录（走默认= cordis），其余 code/pi/standard 等。

### 修复
```yaml
# C:\Users\elohi\.dsh\settings.yaml
agent-presets:
  default: standard   # 原为 cordis
```
settings.yaml 热加载，无需重启。默认 preset 换成 `standard` 后：
- 新会话创建：38.7s → 约 11.6s（standard 挂载 ~4s，余量是 workspace 装配）；
- 无 preset 记录的会话恢复：68.5s → 秒级到十几秒（日志越大越慢，属固有成本）；
- 发送验证：`session.prompt` 602ms 接受。

> 注：26 个**已存 cordis** 的会话仍走 cordis（37s），可在 GUI 预设选择器里单独切换；需要自我修改能力的会话才需要 cordis。



---

## 仓库内容

```
README.md            本文（原因/路径/分析）
patches/             三个 unified diff
scripts/apply.ps1    一键应用补丁到生效副本
scripts/verify.ps1   验证补丁是否已应用
```

## License

MIT
