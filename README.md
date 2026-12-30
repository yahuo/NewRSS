# NewRSS

中文 | [English](#english)

NewRSS 是一个面向 `Reeder` 等 RSS 阅读器的自托管 Reader View 工具。

它会拉取原始 RSS，抓取文章正文并做 Readability 提取，然后重新生成适合阅读器订阅的新 RSS。每条条目都会指向本服务托管的干净网页，你可以直接在阅读器里打开并使用内置网页翻译。

## 功能

- 多 RSS 源管理
- 目录分组
- OPML 导入
- OPML 导出
- 托管阅读器订阅列表（多端共享与 OPML 导出，不触发服务端抓取）
- 自动刷新
- 抓取失败状态展示
- 代理支持
- 自托管正文页输出
- 持久化 Read Later 任务与 Chrome 扩展断点恢复
- HTML 白名单净化、CSP、出站 SSRF/响应大小保护
- SQLite 在线备份（默认保留最近 7 份）

## 工作方式

默认模式是“提取原文，不做服务端翻译”：

- RSS item 的 `link` 指向本服务生成的正文网页
- RSS item 的 `content:encoded` 也是提取后的原文 HTML
- 文章页适合在 Reeder 中打开后再用网页翻译
- 普通 Feed 和 Read Later 条目永久保留；`MAX_ITEMS_PER_FEED` 只控制每次 RSS 输出数量，不会删除历史条目

## 管理入口

- 管理页：`/admin`
- 源列表 API：`GET /api/feeds`
- 新增或更新源：`POST /api/feeds`
- 保存单条稍后读：`POST /api/read-later`
- 创建异步稍后读任务：`POST /api/read-later/jobs`
- 查询异步任务：`GET /api/read-later/jobs/:id`
- 分页搜索稍后读：`GET /api/read-later/items?limit=50&offset=0&q=...`
- 删除源：`DELETE /api/feeds/:name`
- 单源刷新：`POST /api/feeds/:name/refresh`
- 全部刷新：`POST /refresh`
- OPML 导入：`POST /api/opml/import`
- OPML 导出：`GET /opml.xml`
- 托管订阅列表：`GET /api/subscriptions`、`POST /api/subscriptions`、`PUT /api/subscriptions`、`PUT /api/subscriptions/folders`、`DELETE /api/subscriptions?url=...`
- 托管订阅 OPML 导入/导出：`POST /api/subscriptions/import`、`GET /subscriptions.opml`

新增或更新源时，可以额外传 `title` 作为管理页、OPML 和输出 Feed 使用的显示标题；新源留空时默认使用 `name`，更新现有源时留空会保留当前标题，后续刷新也不会用上游 RSS 标题覆盖它。也可以传 `translateEnabled: true`，让后续刷新自动把英文正文翻译成中文；没有配置翻译 provider 时会保留原文。

源 URL 除 RSS/Atom 外，也可以使用标准 Google News Sitemap。比如 Reuters 官方新闻 Sitemap：`https://www.reuters.com/arc/outboundfeeds/news-sitemap/?outputType=xml`。NewRSS 会用其中的文章 URL 抓取正文；开启翻译后，输出方式与普通 RSS 源相同。高频 Sitemap 仍受 `MAX_ITEMS_PER_REFRESH` 限制，应结合刷新间隔评估漏项和翻译调用量。

可在 `.env` 中先按语言和 URL 栏目过滤，再应用每轮条数限制。Reuters 的本地化 URL 语言前缀优先于不完全可靠的 Sitemap 语言字段：

```bash
NEWS_SITEMAP_LANGUAGES=en
NEWS_SITEMAP_SECTIONS=world,business,technology,markets
```

Reuters 的滚动 Sitemap 每页最多 50 条，近期实测只覆盖约 30–40 分钟。为了降低滚动窗口和每轮截断造成的漏项风险，可设置 `MAX_ITEMS_PER_REFRESH=50`，并保持 `REFRESH_INTERVAL_MINUTES` 不超过 `30`；这会增加正文抓取和翻译调用量。

## 快速开始

### 本地运行

```bash
npm install
npm start
```

需要 Node.js `^22.16.0` 或 `>=24.0.0`。

默认地址：

- 管理页：`http://localhost:8787/admin`
- 默认 feed：`http://localhost:8787/feeds/wired.xml`

首次手动刷新：

```bash
curl -X POST http://localhost:8787/refresh \
  -H 'content-type: application/json' \
  -d '{"name":"wired","url":"https://www.wired.com/feed/rss"}'
```

### Docker Compose

1. 准备环境变量

```bash
cp .env.example .env
mkdir -p data backups
```

2. 启动

```bash
docker compose up -d --build
```

如宿主机端口不是 `8787`，设置 `HOST_PORT`；容器内部端口固定为 `8787`，避免原先同时修改 `PORT` 后端口映射失效。

镜像现在以非 root 的 `node` 用户（uid 1000）运行。升级已有的 Linux bind-mount 部署前，先停止旧容器并确认数据、备份目录对 uid 1000 可写；旧版 root 容器创建的文件可一次性处理：

```bash
docker compose down
sudo chown -R 1000:1000 ./data ./backups
```

如果修改过 `BACKUP_HOST_DIR`，把命令中的 `./backups` 换成真实目录。macOS Docker Desktop 通常会映射 bind mount 权限，但升级前仍建议先备份数据库，并用 `docker compose run --rm --user node --entrypoint sh newrss -c 'test -w /app/data && test -w /app/backups'` 验证。

使用 `codex-oauth` 时，不要直接挂载个人 `~/.codex/auth.json`。应把一份标准 Codex auth 文件安装到 NewRSS 专用的可写目录；`data` 已由 Compose 持久化，并被 Git 和镜像构建排除：

```bash
install -d -m 700 data/codex-auth
install -m 600 /path/to/normalized-auth.json data/codex-auth/auth.json
```

然后在 `.env` 中配置：

```bash
TRANSLATION_PROVIDER=codex-oauth
CODEX_AUTH_FILE=/app/data/codex-auth/auth.json
```

必须保证 `codex-auth` 目录可写，因为 OAuth Token 刷新会在同目录生成临时文件，再原子替换 `auth.json`。不要使用只读挂载或只挂载单个 `auth.json` 文件。

3. 检查

```bash
curl http://localhost:8787/admin
curl http://localhost:8787/api/feeds
curl http://localhost:8787/opml.xml
```

## 家庭部署

如果你在家里的 Mac 上长期运行，可以把 `APP_BASE_URL` 配成你自己的内网访问地址，例如：

```bash
APP_BASE_URL=http://your-device-name.sgponte:8787
```

或者任何你实际可访问到这台机器的地址。

这样生成出来的 feed 链接和文章页链接都会稳定指向该地址，而不是容器内部地址。

### 访问边界

NewRSS 按当前自用场景保持**无登录、无 API Token**，并继续监听 `0.0.0.0`。因此只应通过你信任的 Surge Ponte 网络、主机防火墙或同等 ACL 暴露；不要把 `8787` 直接发布到公网。应用会拒绝跨站简单写请求，并对抓取目标执行协议、DNS/IP、逐跳重定向和响应大小检查，但这些保护不等同于入站身份认证。

默认禁止抓取 loopback、私网、link-local、CGNAT 和 metadata 地址。如确实要订阅某个私有站点，可在 `OUTBOUND_ALLOWED_HOSTS` 中按**精确 hostname**列出例外（逗号分隔）；不要配置宽泛域名。

如果宿主机启用了 Surge/Clash Enhanced Mode，公网域名可能被解析到 `198.18.0.0/15` Fake IP。此时可设置 `OUTBOUND_ALLOW_FAKE_IP=true`；该开关只放行**域名解析得到的** Fake IP，直接请求 `198.18.0.0/15` 字面地址仍会被拒绝，其他私网和 metadata 规则保持不变。

## OPML

### 导入

管理页支持直接上传 `OPML` 文件：

- 可以保留 OPML 原有目录结构
- 也可以指定一个目录，把导入的所有源统一放进去

导入时会按 `source_url` 去重，避免把同一个源导入多份。

### 导出

管理页支持导出：

- 全部目录
- 单个目录

也可以直接请求：

```text
/opml.xml
/opml.xml?folder=TECH
```

## 托管阅读器订阅列表

与上方由服务端抓取、抽取正文并重发布的「源列表」（`feeds` 表、`/opml.xml`、`/api/opml/import`）不同，托管订阅列表（`subscriptions` 表）只保存和返回阅读器订阅的全部地址（例如 YouTube 频道、普通 RSS 以及本服务生成的 `/feeds/*.xml`），供多个阅读器共用同一份列表。服务端**绝不会**抓取、刷新或翻译托管订阅列表里的地址。

接口：

- 读取列表：`GET /api/subscriptions` → `{ ok, subscriptions: [{ url, title, folder }], folders: ["新闻", "科技"] }`（`subscriptions` 按加入顺序稳定排序，`folders` 按当前顺序列出全部非空文件夹名）
- 合并新增：`POST /api/subscriptions`，请求体 `{ subscriptions: [{ url, title, folder }] }`；只添加不存在的 `url`，已存在的保持原标题和文件夹不变，返回 `{ ok, added, subscriptions, folders }`
- 批量更新：`PUT /api/subscriptions`，请求体格式相同；只更新已存在 `url` 的 `title` 和 `folder`，不新建，返回 `{ ok, updated, subscriptions, folders }`
- 调整文件夹顺序：`PUT /api/subscriptions/folders`，请求体 `{ folders: ["新闻", "科技"] }`；按给出的顺序保存，忽略当前不存在的文件夹，未列出的现有文件夹保持原相对顺序接在后面，返回 `{ ok, folders, subscriptions }`
- 删除单条：`DELETE /api/subscriptions?url=<URL编码后的地址>`；不存在也返回成功（`deleted: 0`），返回 `{ ok, deleted, subscriptions, folders }`
- OPML 导入：`POST /api/subscriptions/import`，请求体 `{ opmlXml }`；只添加不存在的 `url`，嵌套文件夹取最靠近订阅的那一层，返回 `{ ok, added, total, subscriptions, folders }`
- OPML 导出：`GET /subscriptions.opml`，未分组订阅保持在最前，文件夹按 `folders` 顺序输出标准 OPML

规则说明：

- `url` 去首尾空白，只接受 `http` / `https`，允许局域网和内网主机名；其余按原文保存和比较，不做规范化
- `title` 为空时默认使用 `url`
- `folder` 是单个名称而非路径，去首尾空白后原样保存，名称中的 `/` 不会被拆分或改写
- 文件夹顺序：从未通过 `PUT /api/subscriptions/folders` 调整过时，按 `Intl.Collator('zh-CN', { numeric: true })` 排序；调整过以后，新出现的文件夹排在最后（同一次请求中多个新文件夹按请求先后）；文件夹清空后位置删除，以后同名重新出现算新文件夹；通过一次 `PUT /api/subscriptions` 把文件夹下全部订阅改到不存在的新名时接替原位置，改成已存在的名字视为合并并保留目标文件夹的位置；未分组订阅不参与排序
- `PUT /api/subscriptions/folders` 拒绝非数组、非字符串、空白名称或超过 2000 项的请求（返回 `400` 且不改数据），名称去首尾空白后重复项取第一次出现
- 单次最多 2000 条，沿用 JSON 大小限制和同源写保护；整批校验通过后在同一事务内写入，任一条不合法则整批返回 `400` 且不改数据

## Read Later

你可以把任意网页 URL 直接推送进固定的 `read-later` feed：

```bash
curl -X POST http://localhost:8787/api/read-later \
  -H 'content-type: application/json' \
  -d '{
    "url": "https://x.com/dotey/status/2031231856071372830"
  }'
```

返回结果会包含：

- `articleUrl`：NewRSS 托管的文章页
- `feedUrl`：固定的 `read-later` RSS 地址
- `strategy`：实际采用的导入策略

同步接口为兼容现有调用保留。管理页和 Chrome 扩展使用持久化异步任务，提交会快速返回 `202`：

```bash
curl -X POST http://localhost:8787/api/read-later/jobs \
  -H 'content-type: application/json' \
  -H 'Idempotency-Key: my-save-001' \
  -d '{"url":"https://example.com/article","mode":"auto","translate":true}'

curl http://localhost:8787/api/read-later/jobs/JOB_ID
```

任务的 `queued/running/done/failed` 状态保存在 SQLite；进程重启时，未完成的 `running` 任务会恢复为 `queued`。相同 `Idempotency-Key` 不会重复抓取和翻译；未显式传 key 的失败任务允许在同一个五分钟窗口内重新提交。

可选字段：

- `title`
  手动覆盖标题
- `mode`
  `auto` / `x-direct` / `readability`
- `translate`
  是否翻译，默认 `true`；同一条目正文未变化时会保留已有的成功译文

其中：

- `auto`
  对 `x.com` / `twitter.com` 优先走内置的 X 专用导入链路，失败再回退
- `x-direct`
  强制走内置的 X 专用导入链路
- `readability`
  强制走当前内置的 Readability 抓取逻辑

管理页会把这个 managed feed 固定放到 `Read Later` 目录下，并支持逐条删除 read-later 条目。
管理页的历史列表使用服务端分页和搜索，因此超过 RSS 输出上限的旧条目仍可查找和删除。

### Chrome 一键保存扩展

仓库里附带了一个可直接加载的 Chrome unpacked 扩展，目录在 `extensions/read-later-chrome`。

- 点击工具栏图标就会把当前 `http/https` 页面保存到 `Read Later`
- 默认参数固定为 `mode=auto`、`translate=true`
- 安装步骤和排查说明见 `extensions/read-later-chrome/README.md`

## 永久保留与备份

条目不会自动清理。这样旧文章链接长期有效，但数据库和备份会持续增长；`MAX_ITEMS_PER_FEED` 只是 RSS 视图上限。当前实现通过查询索引、轻量分页、正文复查间隔、带总内存预算的 LRU XML 缓存和 gzip 降低永久保留的运行成本。Read Later 翻译失败会按退避时间自动重试，不会永久停留在首次失败状态。

在线备份命令：

```bash
npm run backup:database
```

- 默认输出：`data/backups`
- Docker Compose 会改为容器内 `/app/backups`，宿主路径由 `BACKUP_HOST_DIR` 指定，默认 `./backups`
- 默认保留：最近 7 份成功备份
- 可通过 `BACKUP_OUTPUT_DIR` 指向另一块磁盘或独立挂载，避免数据库和备份同盘损坏
- 可通过 `BACKUP_RETENTION_COUNT` 调整代数
- 备份会做 SQLite 完整性、外键、校验和、可用空间与跨进程互斥检查

生产环境建议将 `BACKUP_OUTPUT_DIR` 放到独立卷，并按数据库增长量预留至少 7 代空间。

## 订阅站点 Cookie

如果某些站点的 RSS 能看见标题，但正文抓取会被 `403` 或登录墙拦住，可以给 NewRSS 配置文章抓取 cookie。这样服务端抓正文时会只对匹配域名带上这些 cookie。

推荐方式是提供一个 JSON 文件：

```json
{
  "domains": {
    "nytimes.com": {
      "NYT-S": "your-value",
      "nyt-a": "your-value"
    }
  }
}
```

然后设置：

```bash
ARTICLE_COOKIE_FILE=./data/article-cookies.json
```

也支持直接给单个域名传 cookie header：

```bash
ARTICLE_COOKIE_DOMAIN=nytimes.com
ARTICLE_COOKIE_HEADER="NYT-S=...; nyt-a=..."
```

`ARTICLE_COOKIE_FILE` 也兼容常见的浏览器 cookie 导出 JSON 数组格式，只要里面包含 `domain` / `name` / `value` 字段即可。

## 常用环境变量

- `APP_BASE_URL`
  用于生成 RSS 和文章页链接
- `HOST_PORT`
  Docker Compose 暴露到宿主机的端口；容器内部固定使用 `8787`
- `DEFAULT_FEED_NAME`
  默认种子源名称
- `DEFAULT_FEED_URL`
  默认种子源地址
- `DEFAULT_FEED_FOLDER`
  默认种子源目录
- `READ_LATER_FEED_NAME`
  固定稍后读 feed 名称，默认 `read-later`
- `READ_LATER_FEED_TITLE`
  固定稍后读 feed 标题，默认 `Read Later`
- `READ_LATER_FEED_FOLDER`
  固定稍后读 feed 目录，默认 `Read Later`
- `READ_LATER_STORAGE_PATH`
  稍后读导入文件落盘目录，默认 `data/read-later`
- `X_AUTH_TOKEN`
  X 登录态 cookie 中的 `auth_token`
- `X_CT0`
  X 登录态 cookie 中的 `ct0`
- `X_COOKIE_FILE`
  可选，指向一份 JSON cookie 文件；提供后可代替直接写 `X_AUTH_TOKEN` / `X_CT0`
- `X_USER_AGENT`
  可选，覆盖内置的 X 请求 User-Agent
- `X_BEARER_TOKEN`
  可选，覆盖内置的 X 请求 Bearer Token
- `TRANSLATION_PROVIDER`
  可选，翻译接入方式，默认 `openai`。只支持三种：`openai`（OpenAI Chat Completions 格式 API）、`anthropic`（Anthropic Messages 格式 API）、`codex-oauth`（Codex auth.json 登录态）。Gemini、DeepSeek 或 CLIProxyAPI 等请使用 `openai` 并配置其 OpenAI 兼容地址；旧值 `gemini`、`deepseek` 会在启动时报错
- `READ_LATER_TRANSLATION_PROVIDER`
  可选，单独指定稍后读翻译接入方式；留空时继承 `TRANSLATION_PROVIDER`
- `READ_LATER_TRANSLATION_MODEL`
  可选，单独指定稍后读翻译模型，覆盖所用接入方式的模型变量
- `TRANSLATION_CHUNK_MAX_WORDS`
  所有接入方式共用的单个长文分块词数上限，默认 `1200`；未设置时兼容读取旧的 `GEMINI_CHUNK_MAX_WORDS`
- `TRANSLATION_REQUEST_CONCURRENCY`
  Feed 与稍后读共享的单个翻译 provider 请求上限，默认 `6`；单篇长文最多使用其中 `3` 个槽
- `OPENAI_API_KEY`
  使用 `openai` 时所需的 API Key，以 `Authorization: Bearer` 发送；配置 Key 和模型后会自动翻译英文稍后读内容以及开启 `translateEnabled` 的 RSS 源
- `OPENAI_BASE_URL`
  可选，OpenAI 格式 API 基础地址，默认 `https://api.openai.com/v1`，请求 `{OPENAI_BASE_URL}/chat/completions`；例如 DeepSeek 用 `https://api.deepseek.com/v1`，Gemini 用 `https://generativelanguage.googleapis.com/v1beta/openai`
- `OPENAI_MODEL`
  使用 `openai` 时必填的模型名，未设置时不启用翻译
- `OPENAI_TIMEOUT_MS`
  可选，单次请求超时，默认 `90000`
- `OPENAI_EXTRA_BODY`
  可选，合并进请求体的 JSON 对象，用于服务商特有参数，例如 DeepSeek 的 `{"thinking":{"type":"disabled"},"max_tokens":384000}`；不能覆盖 `model`、`messages`、`stream`、`response_format`
- `ANTHROPIC_API_KEY`
  使用 `anthropic` 时所需的 API Key，以 `x-api-key` 发送
- `ANTHROPIC_BASE_URL`
  可选，Anthropic 格式 API 基础地址，默认 `https://api.anthropic.com`，请求 `{ANTHROPIC_BASE_URL}/v1/messages`（末尾带 `/v1` 也可）
- `ANTHROPIC_MODEL`
  可选，模型名，默认 `claude-opus-5-5`
- `ANTHROPIC_MAX_TOKENS`
  可选，单次请求的 `max_tokens`，默认 `16000`
- `ANTHROPIC_TIMEOUT_MS`
  可选，单次请求超时，默认 `90000`
- `ANTHROPIC_EXTRA_BODY`
  可选，合并进请求体的 JSON 对象；不能覆盖 `model`、`max_tokens`、`system`、`messages`、`stream`
- `CODEX_AUTH_FILE`
  可选，使用 `codex-oauth` 时读取并写回的 Codex auth 文件；直接运行默认 `~/.codex/auth.json`，Compose 示例使用专用的 `/app/data/codex-auth/auth.json`
- `CODEX_MODEL`
  可选，Codex OAuth 模型名，默认 `openai-codex/gpt-5.5`
- `CODEX_TIMEOUT_MS`
  可选，Codex 单次请求超时，默认 `90000`
- `TRANSLATE_TARGET_LANGUAGE`
  可选，目标语言，默认 `Simplified Chinese`
- `REFRESH_INTERVAL_MINUTES`
  自动刷新间隔，默认 `30`
- `REFRESH_ON_BOOT`
  启动时是否立即刷新，默认 `true`
- `MAX_ITEMS_PER_REFRESH`
  每次刷新最多处理多少条，默认 `10`
- `MAX_ITEMS_PER_FEED`
  每次生成的 RSS 最多输出多少条，默认 `50`；不删除数据库历史
- `NEWS_SITEMAP_LANGUAGES` / `NEWS_SITEMAP_SECTIONS`
  News Sitemap 语言和 URL 栏目白名单，逗号分隔；默认空表示不过滤
- `FEED_REFRESH_CONCURRENCY` / `ITEM_REFRESH_CONCURRENCY`
  Feed 和文章的有界刷新并发，默认 `2` / `3`
- `ARTICLE_RECHECK_HOURS`
  已有正文再次抓取的最短间隔，默认 `24` 小时；新 GUID 始终立即处理
- `HTTP_TIMEOUT_MS`
  上游抓取超时
- `RSS_MAX_BYTES` / `ARTICLE_MAX_BYTES` / `X_MAX_BYTES`
  三类上游响应的流式字节硬上限
- `RSS_CACHE_MAX_BYTES`
  RSS XML 进程内 LRU 缓存总预算，默认 `67108864`（64 MiB）；单份 XML 超过预算时不缓存
- `OUTBOUND_MAX_REDIRECTS`
  上游逐跳校验后的最大重定向次数，默认 `5`
- `OUTBOUND_ALLOWED_HOSTS`
  允许访问私网地址的精确 hostname 例外列表，逗号分隔；默认空
- `OUTBOUND_ALLOW_FAKE_IP`
  是否允许域名解析到 Surge/Clash 使用的 `198.18.0.0/15` Fake IP，默认 `false`；不放行该网段的字面 IP URL
- `READ_LATER_JOB_CONCURRENCY`
  持久稍后读任务并发数，默认 `1`
- `READ_LATER_RATE_LIMIT_PER_MINUTE`
  每个来源 IP 每分钟可提交的稍后读请求数，默认 `20`
- `USER_AGENT`
  可选，覆盖文章页抓取默认使用的浏览器 User-Agent；默认会使用内置浏览器 UA，兼容 `archive.md` 这类会拦截脚本 UA 的站点
- `UPSTREAM_PROXY_URL`
  给 RSS 抓取和文章页抓取统一走代理，支持 `http://` 和 `socks5://`
- `ARTICLE_COOKIE_FILE`
  可选，文章页抓取 cookie 文件；按域名匹配后只发送到对应站点，适合 NYT 这类订阅站点
- `ARTICLE_COOKIE_DOMAIN`
  可选，配合 `ARTICLE_COOKIE_HEADER` 使用，指定这份 cookie 对哪个域名生效
- `ARTICLE_COOKIE_HEADER`
  可选，给单个域名直接设置 `Cookie` 请求头
- `BACKUP_OUTPUT_DIR` / `BACKUP_RETENTION_COUNT`
  在线备份输出目录和保留代数，默认 `data/backups` / `7`

## 阅读器应用

`apps/` 下是配套的原生阅读器，只做两件事：读 RSS/Atom 和订阅 YouTube 频道。订阅和已读状态存在各设备本机的 SQLite 里，不依赖本服务；在设置里填上本服务的地址后，「收藏」就是这台服务器的 Read Later，所有设备看到的是同一份。

- 添加订阅：RSS/Atom 地址、网站地址（自动发现）、YouTube 频道地址 / `@handle` / 播放列表，或一个 OPML 地址（订阅其中全部源）
- 文件夹、OPML 导入导出（在设置的「订阅」里）、未读/全部、全部标为已读、手动与定时刷新、站点图标
- 中文用霞鹜文楷，英文用 JetBrains Mono；字体由 `apps/fonts/fetch.sh` 下载（约 53 MB），不入库
- 收藏：在设置里填 NewRSS 服务器地址（例如 `192.168.1.10:8787`）。收藏一篇文章就是把它的原文地址存进 Read Later，取消收藏会把它从 Read Later 里永久删除；视频不能收藏
- 视频字幕翻译：在设置的「AI 模型」里填 Base URL（OpenAI 兼容接口，通常以 `/v1` 结尾）和 API Key，再选择或填写模型名。之后看 YouTube 视频时自动翻译为所选目标语言字幕（默认为系统语言），用播放器的字幕按钮开关，「字幕样式」可选仅译文或双语；视频自带目标语言字幕时直接用它，不翻译；没有任何字幕的视频无法翻译。API Key 以明文存在本机数据库里

### iOS / macOS

SwiftUI 多平台工程，iOS 17 / macOS 14 起，没有第三方依赖。

```bash
sh apps/fonts/fetch.sh apps/apple/NewRSS/Fonts
open apps/apple/NewRSS.xcodeproj   # scheme NewRSS，选 My Mac 或一台 iPhone
cd apps/apple/Core && swift test
```

文章里的链接在内置浏览器里打开。在设置的「订阅」里填入本服务的在线订阅地址（例如 `http://192.168.1.10:8787/subscriptions.opml`）后，本机订阅列表会与服务端保持一致，应用内的添加、改名、移动、文件夹改名和删除也会同步写回服务端；该项与用于收藏的「NewRSS 服务器」相互独立。

### Omarchy

Omarchy 4 上的独立应用（Qt 6 / QML 窗口加 Python 后端），跟随系统主题，在 dock 里有自己的图标。装了 ImageMagick 时能显示 WebP/AVIF 图片。

从 pacman 仓库 r12a 安装 `newrss-reader`（包未签名，自带霞鹜文楷）。在 `/etc/pacman.conf` 末尾加入：

```ini
[r12a]
SigLevel = Optional TrustAll
Server = https://github.com/ssdev-labs/homebrew-tap/releases/download/pacman
```

```bash
omarchy update
omarchy pkg add newrss-reader
```

之后用 `omarchy update` 更新。从应用启动器打开 NewRSS，或执行 `newrss-reader`；应用已经开着时，再次启动只会把它的窗口提到前面。网页在 Omarchy 的 web app 窗口里打开，视频在文章里直接播放（`v` 或点封面，播放器自带全屏按钮，`Esc` 退出全屏）。按 `b` 或文章列表左上角的按钮在三栏和两栏（收起订阅栏）之间切换；快捷键列在设置页（`,`）里。

已知问题：系统时区为 UTC 的机器上，内置 YouTube 播放器可能在约 45 秒时黑屏。停止再播可以重新开始；测试中把系统时区设为所在地后播放正常。

应用开着时，顶栏托盘里有它的图标：左键把窗口提到前面，右键菜单里的「设置」打开设置页。界面语言默认跟随系统语言（中文或英文），可在设置的「通用」里切换并立即生效；视频字幕的目标语言和单双语样式可在「字幕」里选择。在设置的「订阅」里除了本地 OPML 导入导出，还可以填写 NewRSS 的在线订阅地址（例如 `http://192.168.1.10:8787/subscriptions.opml`），独立于「服务器」里的 Read Later 地址：填写后本机订阅与服务端列表保持一致（本机多出的订阅会被删除），应用内的添加、改名、移动、文件夹改名和退订都会写回服务端，刷新时先同步列表再抓取文章；留空保存则停止同步并保留本机现有订阅。新图标先出现在托盘的折叠区，要常驻顶栏就在托盘的管理列表里把它固定，列表里它叫 `newrss-reader`。关掉窗口应用就退出，图标随之消失。

图标跟随 Omarchy 的图标集和主题配色：应用启动时发现 `~/.config/omarchy/icons/` 里还没有自己的模板，就把包里的放进去并重画图标，所以第一次启动后图标才换成主题配色。已有的模板不会被覆盖。卸载后模板留在原处，用 `rm ~/.config/omarchy/icons/*/newrss-reader.svg.tpl && omarchy-theme-set-icons` 清掉。

0.1 是 shell 插件。从它升级后，清掉它在 shell 里留下的入口；用 `install.sh` 装过的同样处理。订阅和已读状态在 `~/.local/share/newrss-reader/`，不受影响：

```bash
omarchy plugin disable newrss.reader
rm -rf ~/.config/omarchy/plugins/newrss.reader ~/.local/share/applications/NewRSS.desktop
```

也可以从源码构建，需要 `cmake`、`qt6-base`、`qt6-declarative`、`qt6-svg`、`qt6-webengine` 和 `python`：

```bash
cd apps/omarchy
cmake -B build -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local
cmake --build build && sudo cmake --install build
sudo sh ../fonts/fetch.sh /usr/local/share/newrss-reader/fonts LXGWWenKai
python3 -m unittest discover -s tests
```

发包：改 `apps/omarchy/packaging/PKGBUILD` 里的 `pkgver` 或 `pkgrel` 并提交。`build.sh` 把当前检出的提交打成源码包，在干净的 Arch 容器里按 Omarchy 的软件快照构建；整个过程在一台 Arch 机器上完成，不经过 GitHub Actions：

```bash
cd apps/omarchy/packaging
./build.sh                                 # 需要 podman
./publish.sh newrss-reader-*.pkg.tar.zst   # 加入 r12a 仓库，需要能写 ssdev-labs/homebrew-tap 的 gh 登录
```

## 本地验证

```bash
npm test
npm run test:coverage
npm audit --omit=dev --registry=https://registry.npmjs.org
```

GitHub Actions 会在 Node 22.16 和 Node 24 上执行测试，并检查覆盖率、安全审计和 Docker 启动；Dependabot 每周检查 npm 与 Docker 更新。

## 当前限制

- 某些站点会拦截正文页抓取，可能返回 `401` 或 `403`
- 某些站点只适合摘要模式，不适合全文抓取
- 少数站点可能需要额外的站点级提取规则
- X 页面依赖你自己的登录态 cookie；如果没有提供，X 专用导入会失败
- 某些订阅站点需要你额外提供文章页 cookie，否则服务端正文抓取仍可能返回 `403`
- 配置翻译 provider 后，英文内容会在导入或刷新时额外调用模型翻译，速度会变慢一些
- 当前是单进程服务，适合个人或家庭自用
- 没有应用层登录或 API Token，必须依赖 Surge Ponte/防火墙等可信入站网络边界
- 条目永久保留，需自行监控数据库与 7 代备份的磁盘增长

---

## English

NewRSS is a self-hosted Reader View tool for RSS readers such as `Reeder`.

It pulls original RSS feeds, fetches article pages, extracts readable content with Readability, and republishes a cleaner RSS feed for your reader. Each item points to a reader-friendly page hosted by this service, so you can open it in your RSS app and use built-in webpage translation if needed.

## Features

- Multi-feed management
- Folder grouping
- OPML import
- OPML export
- Hosted reader subscriptions (shared across readers without server-side fetching)
- Automatic refresh
- Refresh error visibility
- Proxy support
- Self-hosted article pages
- Persistent read-later jobs with Chrome extension recovery
- HTML allowlist sanitization, CSP, SSRF controls, and upstream byte limits
- Online SQLite backups retaining the latest seven successful generations

## How It Works

The default mode is “extract original content, no server-side translation”:

- RSS item `link` points to a hosted reader page
- RSS item `content:encoded` contains extracted original HTML
- The hosted page is designed to work well with in-app webpage translation
- Regular and read-later entries are retained permanently; `MAX_ITEMS_PER_FEED` limits RSS output only

## Management Endpoints

- Admin page: `GET /admin`
- Feed list API: `GET /api/feeds`
- Create or update a feed: `POST /api/feeds`
- Save one read-later URL: `POST /api/read-later`
- Create/query read-later jobs: `POST /api/read-later/jobs`, `GET /api/read-later/jobs/:id`
- Search read-later history: `GET /api/read-later/items?limit=50&offset=0&q=...`
- Delete a feed: `DELETE /api/feeds/:name`
- Refresh one feed: `POST /api/feeds/:name/refresh`
- Refresh all feeds: `POST /refresh`
- Import OPML: `POST /api/opml/import`
- Export OPML: `GET /opml.xml`
- Hosted reader subscriptions: `GET /api/subscriptions`, `POST /api/subscriptions`, `PUT /api/subscriptions`, `PUT /api/subscriptions/folders`, `DELETE /api/subscriptions?url=...`
- Hosted subscriptions OPML import/export: `POST /api/subscriptions/import`, `GET /subscriptions.opml`

When creating or updating a feed, you can additionally send `title` as the display title used by the admin page, OPML, and the generated feed. A new feed defaults to `name` when the title is blank; an existing feed keeps its current title when the value is blank, and refreshes do not overwrite it with the upstream RSS title. You can also send `translateEnabled: true` to automatically translate English article content on future refreshes; if no translation provider is configured, the original content is kept.

Feed URLs may also use the standard Google News Sitemap format. For example, Reuters publishes `https://www.reuters.com/arc/outboundfeeds/news-sitemap/?outputType=xml`. NewRSS fetches each discovered article body and applies the same optional translation flow used for ordinary RSS feeds. High-volume sitemaps still obey `MAX_ITEMS_PER_REFRESH`, so choose the refresh interval and translation budget accordingly.

Filter languages and URL sections before the per-refresh item limit by setting:

```bash
NEWS_SITEMAP_LANGUAGES=en
NEWS_SITEMAP_SECTIONS=world,business,technology,markets
```

For Reuters, localized URL prefixes take precedence over the site's unreliable Sitemap language metadata.
Reuters exposes up to 50 entries in its rolling Sitemap page, which recently represented only about 30–40 minutes. To reduce losses from the rolling window and per-refresh limit, set `MAX_ITEMS_PER_REFRESH=50` and keep `REFRESH_INTERVAL_MINUTES` at `30` or lower, after accounting for the additional article-fetch and translation volume.

## Quick Start

### Run locally

```bash
npm install
npm start
```

Requires Node.js `^22.16.0` or `>=24.0.0`.

Default endpoints:

- Admin page: `http://localhost:8787/admin`
- Default feed: `http://localhost:8787/feeds/wired.xml`

Manual first refresh:

```bash
curl -X POST http://localhost:8787/refresh \
  -H 'content-type: application/json' \
  -d '{"name":"wired","url":"https://www.wired.com/feed/rss"}'
```

### Docker Compose

1. Prepare environment variables

```bash
cp .env.example .env
mkdir -p data backups
```

2. Start the service

```bash
docker compose up -d --build
```

The image now runs as the non-root `node` user (uid 1000). Before upgrading an existing Linux bind-mount deployment created by the former root image, stop it and make both mounts writable:

```bash
docker compose down
sudo chown -R 1000:1000 ./data ./backups
```

Replace `./backups` when `BACKUP_HOST_DIR` points elsewhere. Docker Desktop on macOS normally maps bind-mount permissions, but back up first and verify with `docker compose run --rm --user node --entrypoint sh newrss -c 'test -w /app/data && test -w /app/backups'` before the upgrade.

When using `codex-oauth`, do not mount your personal `~/.codex/auth.json`. Install a standard Codex auth file in NewRSS's dedicated writable directory instead. Compose already persists `data`, and both Git and the image build exclude it:

```bash
install -d -m 700 data/codex-auth
install -m 600 /path/to/normalized-auth.json data/codex-auth/auth.json
```

Then configure `.env`:

```bash
TRANSLATION_PROVIDER=codex-oauth
CODEX_AUTH_FILE=/app/data/codex-auth/auth.json
```

The `codex-auth` directory must be writable because OAuth refresh writes a temporary file beside `auth.json` and atomically replaces it. Do not use a read-only mount or bind-mount only the `auth.json` file.

3. Verify

```bash
curl http://localhost:8787/admin
curl http://localhost:8787/api/feeds
curl http://localhost:8787/opml.xml
```

## Home Deployment

For a home Mac deployment, set `APP_BASE_URL` to the real address your phone or reader can reach, for example:

```bash
APP_BASE_URL=http://your-device-name.sgponte:8787
```

You can replace it with any reachable private-network address that fits your setup.

NewRSS intentionally has no login or API token for this personal deployment. Keep port 8787 behind a trusted Surge Ponte network, host firewall, or equivalent ACL; do not expose it directly to the public internet. Outbound fetches still reject non-HTTP schemes, private/metadata targets, unsafe redirects, and oversized responses. Exact private-host exceptions can be listed in `OUTBOUND_ALLOWED_HOSTS`.

Surge/Clash Enhanced Mode may resolve public hostnames into the `198.18.0.0/15` fake-IP range. Set `OUTBOUND_ALLOW_FAKE_IP=true` for that environment. The exception applies only to fake IPs returned for hostnames; literal `198.18.0.0/15` URLs, other private ranges, and metadata targets remain blocked.

## OPML

### Import

The admin page supports uploading an `OPML` file:

- Keep the folder structure from the OPML file
- Or override everything into a single target folder

Import is deduplicated by `source_url` to avoid duplicate feeds.

### Export

The admin page supports exporting:

- All folders
- A single folder

You can also call:

```text
/opml.xml
/opml.xml?folder=TECH
```

## Hosted Reader Subscriptions

Unlike the server-fetched feed list (`feeds` table, `/opml.xml`, `/api/opml/import`), hosted reader subscriptions (`subscriptions` table) store the full list of URLs subscribed by reader apps (such as YouTube channels, ordinary RSS feeds, and NewRSS's own `/feeds/*.xml`). They are strictly separate: the server only stores and returns them and **never** fetches, refreshes, or translates URLs in this list.

Endpoints:

- List: `GET /api/subscriptions` → `{ ok, subscriptions: [{ url, title, folder }], folders: ["News", "Tech"] }` (`subscriptions` in stable insertion order; `folders` lists all distinct non-empty folder names in their current order)
- Merge new items: `POST /api/subscriptions` with `{ subscriptions: [{ url, title, folder }] }`; inserts only missing `url` entries without modifying existing ones, returns `{ ok, added, subscriptions, folders }`
- Update existing items: `PUT /api/subscriptions` with the same payload shape; updates `title` and `folder` for existing `url` entries without creating new ones, returns `{ ok, updated, subscriptions, folders }`
- Reorder folders: `PUT /api/subscriptions/folders` with `{ folders: ["News", "Tech"] }`; saves the given order, ignores non-existent folder names, appends omitted existing folders in their previous relative order, returns `{ ok, folders, subscriptions }`
- Delete one item: `DELETE /api/subscriptions?url=<percent-encoded-url>`; succeeds with `deleted: 0` when absent, returns `{ ok, deleted, subscriptions, folders }`
- Import OPML: `POST /api/subscriptions/import` with `{ opmlXml }`; inserts only missing `url` entries, flattens nested folders to the closest enclosing folder, returns `{ ok, added, total, subscriptions, folders }`
- Export OPML: `GET /subscriptions.opml`, standard OPML with ungrouped items first and folders exported in `folders` order

Validation rules:

- `url` is trimmed and must use `http` or `https`; private/LAN hostnames are allowed; the trimmed URL is stored and compared verbatim without normalization
- `title` defaults to `url` when empty
- `folder` is a flat name rather than a path; it is trimmed and stored verbatim, keeping `/` characters intact
- Folder ordering: before any custom order is saved via `PUT /api/subscriptions/folders`, folders are sorted by `Intl.Collator('zh-CN', { numeric: true })`; after saving a custom order, newly appearing folders are appended to the end (in request order when multiple appear in one request); when a folder becomes empty its position is removed and re-creating the same name treats it as a new folder; renaming a folder in a single `PUT /api/subscriptions` (moving all subscriptions of an existing folder into a brand-new folder name so the old folder becomes empty) preserves its position, while moving into an existing folder merges and keeps the target folder's position; ungrouped subscriptions do not participate in folder ordering
- `PUT /api/subscriptions/folders` rejects non-arrays, non-string elements, blank names, and lists over 2000 items with `400` without modifying data; names are trimmed and duplicates keep their first occurrence
- Up to 2000 items per request under the existing JSON size limit and mutation guard; writes run in one transaction and reject the entire batch with `400` if any item is invalid

## Read Later

You can push any page URL into the fixed `read-later` feed:

```bash
curl -X POST http://localhost:8787/api/read-later \
  -H 'content-type: application/json' \
  -d '{
    "url": "https://x.com/dotey/status/2031231856071372830"
  }'
```

Optional fields:

- `title` to override the detected title
- `mode` with `auto`, `x-direct`, or `readability`
- `translate` as `true` or `false`, default `true`

For X/Twitter URLs, `auto` prefers NewRSS's built-in X importer and falls back only when needed.
When `translate` is `false`, new or changed content is stored without a new translation; an existing successful translation is retained when the source content is unchanged.
The admin page keeps this managed feed under the `Read Later` folder and supports deleting individual read-later items.

The synchronous endpoint remains for compatibility. The admin page and extension use persistent jobs: submission returns `202`, the client polls job state, and interrupted `running` jobs are re-queued after restart. `Idempotency-Key` prevents duplicate fetches when a response is lost; automatically keyed failed submissions can be retried within the same five-minute window.

### Chrome One-Click Extension

The repo also includes an unpacked Chrome extension under `extensions/read-later-chrome`.

- Click the toolbar icon to save the current `http/https` page into `Read Later`
- It always sends `mode=auto` and `translate=true`
- Installation and troubleshooting are documented in `extensions/read-later-chrome/README.md`

## Permanent Retention and Backups

Entries are not pruned automatically, so old article links remain valid while the database and its backups grow over time. Query indexes, paginated history, delayed article rechecks, a byte-bounded LRU RSS cache, and gzip reduce the runtime cost. Failed read-later translations are retried with backoff.

Run an online backup with `npm run backup:database`. It defaults to `data/backups`, retains the newest seven validated backups, checks free space and SQLite integrity, and serializes concurrent processes. Compose maps `/app/backups` from `BACKUP_HOST_DIR` (default `./backups`). Put that path on an independent disk or mount for real disk-failure protection; adjust generations with `BACKUP_RETENTION_COUNT`.

## Subscriber Cookies

If a site exposes an RSS feed but blocks article-page fetching behind a `403` or login wall, NewRSS can send article-fetch cookies only to matching domains.

The preferred option is a JSON file:

```json
{
  "domains": {
    "nytimes.com": {
      "NYT-S": "your-value",
      "nyt-a": "your-value"
    }
  }
}
```

Then configure:

```bash
ARTICLE_COOKIE_FILE=./data/article-cookies.json
```

You can also pass a single-domain cookie header directly:

```bash
ARTICLE_COOKIE_DOMAIN=nytimes.com
ARTICLE_COOKIE_HEADER="NYT-S=...; nyt-a=..."
```

`ARTICLE_COOKIE_FILE` also accepts common browser-export JSON arrays when entries include `domain`, `name`, and `value`.

## Common Environment Variables

- `APP_BASE_URL`
  Base URL used in generated feed and article links
- `HOST_PORT`
  Docker Compose host port; the container always listens on `8787`
- `DEFAULT_FEED_NAME`
  Default seed feed name
- `DEFAULT_FEED_URL`
  Default seed feed URL
- `DEFAULT_FEED_FOLDER`
  Default seed folder
- `READ_LATER_FEED_NAME`
  Fixed read-later feed name, default `read-later`
- `READ_LATER_FEED_TITLE`
  Fixed read-later feed title, default `Read Later`
- `READ_LATER_FEED_FOLDER`
  Fixed read-later feed folder, default `Read Later`
- `READ_LATER_STORAGE_PATH`
  Storage path for imported read-later entries, default `data/read-later`
- `X_AUTH_TOKEN`
  `auth_token` from an authenticated X session
- `X_CT0`
  `ct0` from an authenticated X session
- `X_COOKIE_FILE`
  Optional JSON cookie file path; can be used instead of inline `X_AUTH_TOKEN` / `X_CT0`
- `X_USER_AGENT`
  Optional override for the built-in X request user agent
- `X_BEARER_TOKEN`
  Optional override for the built-in X request bearer token
- `TRANSLATION_PROVIDER`
  Optional translation access mode, default `openai`. Exactly three are supported: `openai` (OpenAI Chat Completions format API), `anthropic` (Anthropic Messages format API), and `codex-oauth` (Codex auth.json credentials). Use `openai` with an OpenAI-compatible base URL for Gemini, DeepSeek, CLIProxyAPI, and similar services; the removed values `gemini` and `deepseek` fail at startup
- `READ_LATER_TRANSLATION_PROVIDER`
  Optional access mode override for read-later translation; inherits `TRANSLATION_PROVIDER` when empty
- `READ_LATER_TRANSLATION_MODEL`
  Optional model override for read-later translation; replaces the model variable of the access mode in use
- `TRANSLATION_CHUNK_MAX_WORDS`
  Shared per-chunk word limit for all access modes, default `1200`; falls back to the legacy `GEMINI_CHUNK_MAX_WORDS` when unset
- `TRANSLATION_REQUEST_CONCURRENCY`
  Shared per-provider request limit across feeds and read-later, default `6`; one long article uses at most `3` of those slots
- `OPENAI_API_KEY`
  API key for `openai`, sent as `Authorization: Bearer`; with a key and model set, English read-later articles and feeds with `translateEnabled=true` are translated automatically
- `OPENAI_BASE_URL`
  Optional OpenAI-format API base URL, default `https://api.openai.com/v1`; requests go to `{OPENAI_BASE_URL}/chat/completions`. For example, DeepSeek uses `https://api.deepseek.com/v1` and Gemini uses `https://generativelanguage.googleapis.com/v1beta/openai`
- `OPENAI_MODEL`
  Model name, required for `openai`; translation stays disabled when it is empty
- `OPENAI_TIMEOUT_MS`
  Optional request timeout in milliseconds, default `90000`
- `OPENAI_EXTRA_BODY`
  Optional JSON object merged into the request body for provider-specific parameters, such as DeepSeek's `{"thinking":{"type":"disabled"},"max_tokens":384000}`; it cannot override `model`, `messages`, `stream`, or `response_format`
- `ANTHROPIC_API_KEY`
  API key for `anthropic`, sent as `x-api-key`
- `ANTHROPIC_BASE_URL`
  Optional Anthropic-format API base URL, default `https://api.anthropic.com`; requests go to `{ANTHROPIC_BASE_URL}/v1/messages` (a trailing `/v1` is accepted)
- `ANTHROPIC_MODEL`
  Optional model name, default `claude-opus-5-5`
- `ANTHROPIC_MAX_TOKENS`
  Optional `max_tokens` per request, default `16000`
- `ANTHROPIC_TIMEOUT_MS`
  Optional request timeout in milliseconds, default `90000`
- `ANTHROPIC_EXTRA_BODY`
  Optional JSON object merged into the request body; it cannot override `model`, `max_tokens`, `system`, `messages`, or `stream`
- `CODEX_AUTH_FILE`
  Optional Codex auth file read and updated by `codex-oauth`; direct runs default to `~/.codex/auth.json`, while the Compose example uses dedicated `/app/data/codex-auth/auth.json`
- `CODEX_MODEL`
  Optional Codex OAuth model name, default `openai-codex/gpt-5.5`
- `CODEX_TIMEOUT_MS`
  Optional Codex request timeout in milliseconds, default `90000`
- `TRANSLATE_TARGET_LANGUAGE`
  Optional target language, default `Simplified Chinese`
- `REFRESH_INTERVAL_MINUTES`
  Auto-refresh interval, default `30`
- `REFRESH_ON_BOOT`
  Whether to refresh immediately on startup, default `true`
- `MAX_ITEMS_PER_REFRESH`
  Max items processed per refresh, default `10`
- `MAX_ITEMS_PER_FEED`
  Max items emitted per RSS response, default `50`; stored history is not deleted
- `NEWS_SITEMAP_LANGUAGES` / `NEWS_SITEMAP_SECTIONS`
  Comma-separated News Sitemap language and URL-section allowlists; empty values disable filtering
- `FEED_REFRESH_CONCURRENCY` / `ITEM_REFRESH_CONCURRENCY`
  Bounded feed/article refresh concurrency, defaults `2` / `3`
- `ARTICLE_RECHECK_HOURS`
  Minimum re-fetch interval for an existing article body, default `24`; new GUIDs are immediate
- `HTTP_TIMEOUT_MS`
  Upstream fetch timeout
- `RSS_MAX_BYTES` / `ARTICLE_MAX_BYTES` / `X_MAX_BYTES`
  Streamed upstream response limits
- `RSS_CACHE_MAX_BYTES`
  Total in-process LRU budget for rendered RSS XML, default `67108864` (64 MiB); oversized single XML responses are not cached
- `OUTBOUND_MAX_REDIRECTS` / `OUTBOUND_ALLOWED_HOSTS`
  Redirect limit and exact private-host exception list
- `OUTBOUND_ALLOW_FAKE_IP`
  Allow hostname DNS results in the Surge/Clash `198.18.0.0/15` fake-IP range, default `false`; literal URLs in that range remain blocked
- `READ_LATER_JOB_CONCURRENCY` / `READ_LATER_RATE_LIMIT_PER_MINUTE`
  Persistent job concurrency and per-IP submission limit
- `USER_AGENT`
  Optional override for the browser-style User-Agent used for article-page fetches; by default NewRSS uses a built-in browser UA so sites like `archive.md` do not reject the request as a script client
- `UPSTREAM_PROXY_URL`
  Proxy used for RSS fetches and article-page fetches; supports `http://` and `socks5://`
- `ARTICLE_COOKIE_FILE`
  Optional article-fetch cookie file. Cookies are matched by domain and only sent to matching sites
- `ARTICLE_COOKIE_DOMAIN`
  Optional domain used together with `ARTICLE_COOKIE_HEADER`
- `ARTICLE_COOKIE_HEADER`
  Optional raw `Cookie` header for a single article domain
- `BACKUP_OUTPUT_DIR` / `BACKUP_RETENTION_COUNT`
  Online backup directory and generations, defaults `data/backups` / `7`

## Reader Apps

`apps/` holds native companion readers that do two things only: read RSS/Atom feeds and follow YouTube channels. Subscriptions and read state live in a local SQLite file on each device and do not depend on this service. Once the address of this service is entered in Settings, the reader's starred list is the server's Read Later, shared by every device.

- Subscribe by RSS/Atom address, site address (autodiscovery), YouTube channel address / `@handle` / playlist, or an OPML address (subscribes to every feed in it)
- Folders, OPML import and export, unread/all, mark all read, manual and timed refresh, site icons
- Chinese is set in LXGW WenKai and Latin text in JetBrains Mono; `apps/fonts/fetch.sh` downloads them (about 53 MB), they are not kept in the repository
- Starring saves the article's original address to Read Later; removing the star deletes it from Read Later for good. Videos cannot be starred
- Video subtitle translation: enter a base URL (an OpenAI-compatible API, usually ending in `/v1`) and an API key under "AI Model" in Settings, then choose or type a model name. YouTube videos then translate captions into the chosen target language (defaulting to the system language), switched by the player's own captions button; "Subtitle Style" switches between Translation Only and Bilingual. Subtitles already in the target language are used as they are, and a video without any captions cannot be translated. The API key is kept in plain text in the local database

iOS / macOS (SwiftUI, iOS 17 / macOS 14 and later, no third-party dependencies):

```bash
sh apps/fonts/fetch.sh apps/apple/NewRSS/Fonts
open apps/apple/NewRSS.xcodeproj   # scheme NewRSS
cd apps/apple/Core && swift test
```

Links inside articles open in the built-in browser. Entering this service's hosted subscription URL (for example `http://192.168.1.10:8787/subscriptions.opml`) under Settings -> Subscriptions keeps local subscriptions in sync with the server and writes additions, renames, moves, folder renames, and deletions back to it; this setting is separate from the NewRSS server address used for Read Later.

Omarchy (a standalone app for Omarchy 4: a Qt 6 / QML window over a Python backend, with its own dock icon; ImageMagick adds WebP/AVIF pictures). Install `newrss-reader` from the r12a pacman repository; the packages are not signed. Add this to the end of `/etc/pacman.conf`:

```ini
[r12a]
SigLevel = Optional TrustAll
Server = https://github.com/ssdev-labs/homebrew-tap/releases/download/pacman
```

```bash
omarchy update
omarchy pkg add newrss-reader
newrss-reader   # or open NewRSS from the app launcher
```

Later versions arrive with `omarchy update`. Starting the app again raises the window that is already open. Pages open in an Omarchy web app window, and videos play inside their articles (`v` or a click on the picture; the player has its own full-screen button, and `Esc` leaves full screen). `b`, or the button at the top left of the article list, switches between three columns and two (the subscriptions folded away); the other shortcuts are listed in the settings (`,`).

Known issue: on a machine whose system time zone is UTC, the built-in YouTube player may go black after about 45 seconds. Stopping the video and playing it again starts it over; in our tests it played normally once the system time zone was set to the local one.

While the app is open it has an icon in the tray of the top bar: a click brings the window forward, and "Settings" in its right-click menu opens the settings. The interface language follows the system language by default (Simplified Chinese or English) and can be switched immediately under Settings -> General; subtitle target language and style are configured under Settings -> Subtitles. Under Settings -> Subscriptions, alongside local OPML import and export, you can set a NewRSS online subscription URL (for example `http://192.168.1.10:8787/subscriptions.opml`), independent of the Read Later server URL under Settings -> Server: local subscriptions then mirror that list (extra local feeds are removed), in-app add, rename, move, folder rename, and unsubscribe write back to the server, and full refreshes sync the list before fetching articles; clearing the URL stops syncing and keeps current local subscriptions. A new icon starts in the tray's drawer; pin it from the tray's list, where it is named `newrss-reader`, to keep it on the bar. Closing the window quits the app and the icon goes with it.

The icon follows Omarchy's icon sets and the theme's colors: when the app starts and its templates are not yet in `~/.config/omarchy/icons/`, it puts the packaged ones there and has the icons drawn again, so the themed icon appears after the first start. A template already there is left alone. Removing the package leaves the templates; `rm ~/.config/omarchy/icons/*/newrss-reader.svg.tpl && omarchy-theme-set-icons` clears them.

0.1 was a shell plugin. After upgrading from it, or from a copy `install.sh` made, remove what it left in the shell; the subscriptions in `~/.local/share/newrss-reader/` stay:

```bash
omarchy plugin disable newrss.reader
rm -rf ~/.config/omarchy/plugins/newrss.reader ~/.local/share/applications/NewRSS.desktop
```

Or build from source, which needs `cmake`, `qt6-base`, `qt6-declarative`, `qt6-svg`, `qt6-webengine` and `python`:

```bash
cd apps/omarchy
cmake -B build -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local
cmake --build build && sudo cmake --install build
sudo sh ../fonts/fetch.sh /usr/local/share/newrss-reader/fonts LXGWWenKai
python3 -m unittest discover -s tests
```

To publish, raise `pkgver` or `pkgrel` in `apps/omarchy/packaging/PKGBUILD` and commit, then run `./build.sh` (packs the commit that is checked out and builds it in a clean Arch container against Omarchy's package snapshot; needs podman) and `./publish.sh newrss-reader-*.pkg.tar.zst` (needs a gh login that may write to ssdev-labs/homebrew-tap) in that folder. Neither uses GitHub Actions.

## Local Verification

Run `npm test`, `npm run test:coverage`, and `npm audit --omit=dev --registry=https://registry.npmjs.org`. GitHub Actions covers Node 22.16/24, coverage, audit, and a Docker smoke test; Dependabot checks npm and Docker weekly.

## Current Limitations

- Some publishers block article-page fetching and may return `401` or `403`
- Some feeds are only practical in summary mode
- A few sites may require additional site-specific extraction rules
- X importing depends on your own authenticated X cookies
- Some subscriber-only publishers still need you to provide article cookies, otherwise server-side extraction may return `403`
- Importing or refreshing English content is slower when server-side translation is enabled
- The current runtime model is a single-process service intended for personal or home use
- There is no application login or API token; a trusted Ponte/firewall boundary is required
- Permanent retention requires monitoring database and backup disk growth
