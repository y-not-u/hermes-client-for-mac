# 协议约定与实现边界

官方源码基线：[c57331677d7fc46298a7159cf3a650853f0966c5](https://github.com/NousResearch/hermes-agent/tree/c57331677d7fc46298a7159cf3a650853f0966c5)。本文描述当前客户端实际使用的契约。客户端没有启动时的 git revision 校验；方法不可用、响应非 JSON 或原生认证能力缺失时会显示错误并提示检查版本。

## 会话写入版本快照

归档、重命名与删除额外对照官方源码 [4dcef215](https://github.com/NousResearch/hermes-agent/tree/4dcef215cfe41bd2d02c2d1dad6e257a18101216) 的 `hermes_cli/web_routers/sessions.py` 与 `hermes_cli/web_server_sessions.py`。新版后端拒绝不带修改身份的旧请求，并返回 HTTP 409 `client_upgrade_required`。

每次操作先 GET `/api/sessions/{storedID}/mutation-snapshot?profile=…`，读取 `runtime_revision` 与非空的 `runtime_generation`。PATCH body 或 DELETE query 携带唯一 `request_id`、`expected_revision` 及可用的 `expected_generation`，使用与快照相同的 profile。只有快照接口返回 404/405 时使用旧请求格式；认证、服务异常或无效快照不触发旧格式写入。版本冲突不自动刷新快照或重发，保留本地会话状态并提示用户刷新后重试。此源码对照不等于真实服务操作验证。

已知后端兼容问题：`4d043038` 的历史元数据授权未包含旧客户端使用的 `source=dashboard`，可能出现快照 `exists=true`、PATCH 却返回 404 `not_found`。这是服务端历史来源判定问题；当前实机使用 [后端兼容补丁](patches/hermes-dashboard-history-control.patch)，保留原有用户归属检查，客户端不会绕过服务端授权。实机验证见 [VALIDATION.md](VALIDATION.md)。

## Task Inbox（源码契约）

收件箱额外对照官方 revision `208a7834eeb0c7f929fdbf77617df7831798701d` 的 `gateway/session_inbox.py`、`gateway/session_controls.py`、`cron/inbox.py` 与桌面 inbox store。它是定时任务结果，不是通用待办事项。`inbox.list.items` 每项含 `session_id`, `job_id`, `job_name`, `delivered_at`（Unix 秒）, `preview`, `unread`, `running`。`unread_count` 对应最新 200 条，因此原生客户端始终请求 200 条并限制内存记录数。读状态归服务端所有，与其他客户端共享；乐观写入失败回滚，写入完成前启动的旧列表不能覆盖写入结果，完成后新列表恢复服务端权威。

`gateway.ready.payload.change_events` 表示全局变化事件可用；`event` 中的 `params.type=sessions.changed` 没有 session_id，必须在会话路由前处理。收件箱事件合并窗口 1.5 秒，聊天会话列表以 1 秒合并窗口静默刷新（不闪烁加载态、不覆盖搜索防抖、保留已加载分页与未写库标题），请求期间最多保留一次后续刷新；未宣布推送能力时收件箱每 60 秒低频刷新。连接、重连、profile 切换、进入收件箱和手动操作也刷新。入口固定在 profile 滚动列表下方，不依赖接口探测结果；`inbox.list` 返回 `-32601` 时在页面显示服务不支持并允许重试，临时错误保留缓存。`inbox.read` 失败只回滚已读状态并提示错误，保留已经加载的列表。

查看结果保留原聊天选择和草稿，使用既有每页 20 条 REST 历史和 `omit_messages=true` 恢复状态。收件箱详情不提供输入、模型修改、打断、审批或澄清响应，也不自动处理未知运行请求。完成结果可显式“继续对话”；真正转换在后端 `prompt.submit` 发生，且仅允许网关从真实认证/transport 推导的 `gui` surface。现有 `/api/ws` 登录票据/legacy-token 路径保持不变，客户端不宣称 `desktop_local` 或伪造 capability。`gui` 创建标签使最新后端普通 GUI 定时任务默认投递收件箱（Bot Chat 例外），它本身不授予继续权限。真实服务票据与继续行为仍须实机验证；mock 只能验证原生行为和请求契约。

## HTTP

| 接口 | 用途与归属 |
| --- | --- |
| GET `/api/status` | REST 连通性、`auth_required` 与 `auth_flows` 能力 |
| GET `/api/profiles` | `profiles` 列表，按服务保存显示顺序；服务端没有图标字段，emoji 图标仅保存在本机 UserDefaults |
| GET `/api/sessions?profile=…&exclude_sources=cron` | 当前 profile 的历史，排除定时任务运行会话，40 条分页 |
| GET `/api/sessions/search?profile=…&q=…&exclude_sources=cron` | 搜索当前 profile 历史，排除定时任务运行会话 |
| GET `/api/sessions/{storedID}/messages?profile=…` | 首屏读取最新历史、按需读取更早记录，每页 20 条，`inline_images=false` |
| GET `/api/fs/read-data-url?path=…&profile=…&session_id=…` | 按助手回答中的 `MEDIA:` 路径读取图片或文件，返回 `dataUrl`；使用持久会话 ID 和现有认证 |
| PATCH `/api/sessions/{storedID}` | JSON body 含 `profile` 和 `title`，重命名 |
| PATCH `/api/sessions/{storedID}` | JSON body 含 `profile` 和 `archived=true`，归档；列表与搜索隐藏归档记录 |
| DELETE `/api/sessions/{storedID}?profile=…` | 删除确认后移除所属 profile 的会话历史 |
| GET `/auth/native/authorize` | 系统浏览器，随机 loopback 回调、state、S256 PKCE |
| POST `/auth/native/token` | `code` 和 `code_verifier` 换取凭据 |
| POST `/auth/native/refresh` | `refresh_token` 和 `provider` 刷新，合并并发刷新请求 |
| POST `/api/auth/ws-ticket` | 远程 Bearer 凭据换取 WebSocket 票据 |

服务地址规范化后成为身份的一部分；不同 scheme、host、port、path 视为不同服务。地址不接受 userinfo、query 或 fragment。REST 全部在 `HermesClient`，视图不拼接协议。

## WebSocket JSON-RPC

聊天、模型与能力协商 RPC 输入集中在 `HermesRPCRequest`，通过 `HermesClient.execute` 执行；返回值保留开放 JSON，继续由领域解析器校验，以容忍新增字段并保留接收序号。模型目录加载状态和迟到响应保护由可注入执行协议的 `ModelCatalogStore` 管理。

共享 `/api/ws` 连接。loopback 使用 `?token=…`；官方认证模式使用 `?ticket=…`。连接后首先调用 `client.capabilities`，声明 `server_requests=true`。请求按 JSON-RPC ID 匹配 continuation，90 秒超时；socket 断开会让所有等待请求失败，不自动重发。

| 方法 | 参数与行为 |
| --- | --- |
| `runtime.describe` / `session.describe` | 无参数；优先调用 `runtime.describe`，失败时回退 `session.describe`（均失败保留 `source=dashboard` 与 `close_on_disconnect=false`）。`session_create.sources` 包含 `gui` 时选择 `gui`；`runtime.describe` 或返回非空 `session_create.parameters` 的 `session.describe` 中若未包含 `close_on_disconnect`，则新建会话时省略该字段；`capabilities` 包含 `durable-admission-v1` 时启用持久准入参数（`prompt.submit` 携带 `submission_id`） |
| `session.create` | `profile`, 协商后的 `source=gui`（旧版 `dashboard`）, 仅在服务端能力包含 `close_on_disconnect` 或未提供参数契约的旧版服务上传 `close_on_disconnect=false` |
| `inbox.list` | `profile`, `limit=200`；当前 profile 最新定时任务结果与 `unread_count` |
| `inbox.read` | `profile`, 持久 `session_id`, `read`；返回 `session_id`, `unread` |
| `session.resume` | `profile`, 持久 `session_id`, `omit_messages=true`；只获取运行状态、inflight 和待处理请求，不传输完整历史 |
| `prompt.submit` | `profile`, 运行时 `session_id`, `text`；运行中的“完成后发送”额外传 `queued=true`；服务端声明 `durable-admission-v1` 时额外传 `submission_id`（UUID），并接受 `started` / `queued` 返回状态 |
| `session.redirect` | `profile`, 运行时 `session_id`, `text`，取消当前模型请求并改向；普通追加不调用 |
| `session.steer` | `profile`, 运行时 `session_id`, `text`，在下一工具边界注入补充要求；当快照、回执或事件提供 `execution_generation` 时一并携带 |
| `model.options` | `profile`，已打开会话额外传运行时 `session_id`；读取 `providers` 和当前 `model/provider`，手动刷新传 `refresh=true` |
| `config.set` | `profile`, 运行时 `session_id`, `key=model`, `value=<model> --provider <slug> --session`；收到 `confirm_required` 时展示服务端提示，用户确认后才额外传 `confirm_expensive_model=true` |
| `session.interrupt` | `profile`, 运行时 `session_id`（已知 `execution_generation` 时一并携带），只停止目标任务 |
| `approval.request` 事件 / `approval.respond` | 服务端通过 `event` + `params.type=approval.request` 下发审批（重连走 `session.resume.prompts` 中 `kind=approval` 项，结算/取消走 `approval.settled` 与 `approval.cancelled`）；卡片按 `kind`（`command` / `access` / `network`）展示 `description`、`risk`、`command`、`path`（含 `access` 读写级别）或 `host`/`label`，以及服务给出的 `choices`（`deny` / `once` / `session` / `always`）；响应调用 `approval.respond(profile, session_id, execution_generation, prompt_id, choice)`，收到 `status=resolved` 或 `already_resolved` 后移除卡片 |
| `clarify.request` 事件 / `clarify.respond` | 逐题请求从 `payload` 或 `session.resume.prompts` 的 `kind=clarify` 项读取 `prompt_id`、`execution_generation`、`question`、`choices`、`multi_select`。用 `clarify.respond(profile, session_id, execution_generation, prompt_id, answer)` 回答；跳过发空字符串，多选发 JSON 数组字符串。收到 `resolved`、`already_resolved` 或匹配的 `clarify.settled` 后关闭。 |
| 服务端批量 `clarify` 请求 | `params.questions` 为 1–5 个 `{qid, question, choices?, multi_select}`。卡片按题作答；单选/多选回 `choices` 原文，开放题与「其他」回自由文本，多选额外把答案编成 JSON 数组字符串。提交用原 JSON-RPC ID 回 `result={answers:{qid: string}, outcome:"submitted"}`；「取消本轮提问」回 `result={}`（服务端按 cancel-all 处理），不回 `-32601` |
| 服务端 `secret` 请求 | `params` 含 `env_var` 与 `prompt`。卡片使用掩码输入框采集密钥（输入值仅保存在视图临时状态，不落盘、不写日志）；提交用原 JSON-RPC ID 回 `result={value: "<secret>"}`，跳过回 `result={value: ""}`；`request.cancel` 与 `session.resume.open_requests` 按 id 同步生命周期 |
| 服务端 `sudo` 请求 | `params` 含脱敏后的 `command`（及可选 `description`）。卡片展示命令并使用掩码输入框采集密码（密码仅保存在视图临时状态，不落盘、不写日志）；提交用原 JSON-RPC ID 回 `result={value: "<password>"}`，取消回 `result={value: ""}`（服务端按拒绝提权处理）；`request.cancel` 与 `session.resume.open_requests` 按 id 同步生命周期 |

对照上游 [session_cli_turn.py](https://github.com/NousResearch/hermes-agent/blob/1e24bd8c26b0a376be5cd5dbc13a7e490fd5355a/gateway/session_cli_turn.py#L213-L220) 与 [session_pending_controls.py](https://github.com/NousResearch/hermes-agent/blob/1e24bd8c26b0a376be5cd5dbc13a7e490fd5355a/gateway/session_pending_controls.py#L87-L101)，本客户端提交消息时未设置 `clarify_batch=true`，默认接收逐题事件。两种请求都只在所属会话内显示交互卡片，重连时 `prompts` 和 `open_requests` 分别更新各自的待答项。切换会话时保留草稿，服务端计时继续。

批量 `clarify`、`secret`、`sudo` 属服务端→客户端阻塞请求族，回答前 agent 线程停在同一处等待。服务端只有在连接声明过 `client.capabilities {server_requests: true}` 时才发送这类请求，未声明会直接跳过并让工具拿到 `outcome=undelivered`；因此客户端不得在未实现对应方法时声明该能力。请求的 id 形如 `srq-<12 hex>`，与客户端自造的 `mac-` 前缀 ID 不冲突。撤回走全局 `event` + `params.type=request.cancel`，`payload={id, method, reason}`，按 id 移除对应卡片。重连时 `session.resume` 的 `open_requests` 会重新投递仍未回答的请求，快照携带该字段时以它为准：不在其中的卡片视为已被回答或撤回。`choices` 里首项带 `(Recommended)` 后缀，属于展示标记，回包前需去掉，否则会污染 `user_response`。多选答案在工具侧由 JSON 数组字符串解码，跳过某题发 `null`。服务端另有 `clarify.lock`（逐题加锁，`{request_id, question_id, answer}` → `{status, remaining}`），本客户端不做提前加锁，只在最后一次性提交整组答案。

源码参考中的 `idempotency_key`（create）和 `inline_images`（resume）是可选扩展参数，但实测 Hermes 0.21.5 严格拒绝这些额外 RPC 参数。客户端统一省略它们，保持同一套请求；没有失败后切换协议或自动再次 create 的逻辑，也不依赖幂等键进行重试。

同一 profile 下的不同会话可以并发发送和生成回答；提交中的互斥按会话隔离，某会话结果未知不阻止其他会话发送。会话列表按各自运行状态显示呼吸小蓝点，结果未知显示“待确认”，完成后清除运行标识，尚未查看的会话显示橘黄色边框，打开该会话后清除边框。运行中的当前会话可以继续发送补充消息。默认使用不取消当前模型请求的 `session.steer`，保留当前回答的流式归属；补充消息显示“已提交补充，等待执行边界”。服务在执行边界注入要求，本轮未消费的 steer 由服务安排续轮。仅收到 `rejected`、方法不存在（`-32601`）、不支持能力（`4010`）或轮次过期（`4001 stale_generation`）时以 `prompt.submit(queued=true)` 提交下一轮。显式“完成后发送”直接排队。普通追加不调用会取消当前模型请求的 `session.redirect`。严格拒绝扩展参数的老服务会显示提交失败并保留可恢复草稿，不退回普通 submit。超时、断线、未知响应不自动重发。接收状态不能保证模型已经采用。

`inflight.corrections` 用于恢复运行中补充消息。RPC 错误保留数值 code，仅以明确的拒绝判断后续接口尝试。

持久 ID 与运行时 ID 分开维护。会话归属键为 `(service, profile, storedID)`；事件 `params.session_id` 通过运行时路由表归属该键。切换界面不改变路由。每次连接建立新 generation，旧连接和迟到 REST 回包不能修改新服务状态。绑定运行时 ID 前到达的事件有数量受限的缓冲。

事件以 `method=event`、`params.type` 和 `params.payload` 传输。客户端处理 `message.start/delta/interim/complete`、`tool.start/complete`、`approval.request/settled/cancelled`、`clarify.request/settled`、`error`、`request.cancel`、`session.title` 与 `sessions.changed`；未知事件忽略。`session.title` 在会话路由与水位过滤前即时更新会话列表和置顶项标题（兼容持久 ID 与运行时 ID）；未推送标题事件的服务上，首轮发送后、回复完成及 `session.resume` 快照也会异步刷新总结标题。未知服务端请求返回 JSON-RPC `-32601` 并提示不支持，不批准工具。流式更新约 40 ms 合并刷新，空闲时没有持续高频轮询。

## 恢复与数据

断线保留可见消息；生成中的会话标记结果不确定。自动重连按 2、4、8、16、30 秒退避，重新查询 profiles 和已打开会话 snapshot，包括后台会话与未完成审批。达到重试上限后提示手动重连。不能 resume 时尝试读取历史，并显示只读原因，不尝试其他协议。

恢复时先通过 REST 读取最近 20 条原始记录，再通过 `session.resume(omit_messages=true)` 获取较新的运行状态与 inflight。更早历史仅在点击“加载更早消息”时分页读取；关闭 REST 内联图片，只保留非隐藏的 user/assistant 文本，不保留历史 tool/system 记录。分页 offset 按服务端原始记录数推进，不能按过滤后的可见消息数推进。当前 REST 接口不支持按 role 排除工具结果，所以小页中仍可能传输工具原文，但不会通过 WebSocket 重复传输整段历史。运行期间的工具状态与审批仍照常处理。加载指示器使用覆盖层，避免反复插入消息列表而改变滚动布局。

参考 [Wave 的 gateway client](https://github.com/RenanQueiroz/wave-for-hermes/blob/main/src/services/gateway/gateway-client.ts) 的 metadata-only resume，以及 [官方 REST 历史分页接口](https://github.com/NousResearch/hermes-agent/blob/c57331677d7fc46298a7159cf3a650853f0966c5/hermes_cli/web_routers/sessions.py)。不通过扩大 WebSocket 消息上限来掩盖完整历史传输问题。

切换服务会断开旧连接并丢弃运行时映射，但仅在服务端支持时传 `close_on_disconnect=false`，不要求服务端停止任务。UserDefaults 中的草稿、选中会话和 profile 顺序按服务隔离；Keychain 中凭据同样按规范化地址隔离。没有导出或复制服务端配置、记忆、数据库的功能。

## 回答中的远程图片与文件

助手回答里的 `MEDIA:/absolute/path.png`、`MEDIA:~/path.png` 和 `![图片说明](/absolute/path.png)` 显示为图片卡片，支持 png、jpg/jpeg、gif、webp、bmp。`MEDIA:` 中带空格的路径可用单引号、双引号或反引号包住。Markdown 图片支持服务器绝对路径和 `~/` 路径，带空格时可写成 `![图片说明](</absolute/my chart.png>)`，也可以用 `%20` 编码空格。代码围栏、引用、行内代码示例、用户消息和工具详情不会触发读取。`MEDIA:` 指向的其他绝对路径（如导出的 `.crt`、`.pdf`、`.zip`）显示为文件卡片，点击“下载”时才读取。同一回答里的相同路径只展示一次。

图片请求沿用 `HermesClient.rest` 的 Bearer/session token 认证、令牌刷新与服务地址前缀。只请求用户配置的服务上的 `/api/fs/read-data-url`，传 `profile` 和持久 `session_id`，不向其他站点发送凭据、不回退到更宽的文件读取接口。文件、会话或接口不存在、权限拒绝、大小限制等失败会保留远程路径并显示重试按钮。客户端接受最多 16 MB 的 base64 图片，解码尺寸最多 4000 万像素；预览缩略图最长边 1600 像素。gif 预览为静态首帧。

非图片文件复用同一接口：服务端按扩展名返回 `data:<mime>;base64,…`（`.crt` 为 `application/x-x509-ca-cert`），客户端只做 base64 与 16 MB 上限校验。下载结果不进入 200 MB 图片缓存，也不在未确认时写入磁盘：点击“下载”后读取字节，随即弹出 `NSSavePanel`，用户选定位置（默认文件名为远程路径的文件名）才 `atomic` 写入；取消保存则丢弃字节。卡片显示文件名、远程路径、失败原因与“在 Finder 中显示”，右键可复制远程路径。选择使用 `read-data-url` 而不是 `/api/fs/download`，因为当前固定的服务基线已提供前者，后者在 0.21.5 实测服务上未验证。

原图缓存在 `~/Library/Caches/com.hermes.mac/Media`，缓存键包含 `(service, profile, storedID, messageID, path)`，避免不同会话复用 scratch 路径时串图。并发读取合并；缓存可跨应用重启读取，上限 200 MB，按保存时间淘汰旧文件。下载过的图片可在源文件被清理后继续查看，直到本地缓存被淘汰。点击图片打开大图并缩放，保存按钮导出原图。大图由聊天根视图呈现，查看期间暂停聊天自动滚动。

源码参考为官方 [文件路由](https://github.com/NousResearch/hermes-agent/blob/c57331677d7fc46298a7159cf3a650853f0966c5/hermes_cli/web_routers/files.py#L907)。这使用已有 Hermes 能力，无需修改远程服务；老版本没有该接口时显示失败提示。

源码契约依据为官方 `hermes_cli/web_routers/{profiles,sessions,status,chat_ws}.py`、`hermes_cli/dashboard_auth/{routes,native_flow}.py`、`plugins/dashboard_auth/basic/__init__.py` 和 `tui_gateway` 的 session/prompt 方法。真实测试服务返回版本 0.21.5，未报告 git SHA，不能称固定参考 revision 已实机验证。

### 流式恢复的水位边界

当前后端快照没有与通知流共享的服务端水位。客户端记录接收次序，以 inflight 快照覆盖此前流式文字，工具事件按稳定 ID 保留；历史请求开始后、恢复响应之前到达的 `message.complete` 仍按最终全文校正显示，相同末尾全文不重复追加。REST 页面与运行状态不是原子快照。快照构建与响应之间并发发出的少量 delta 可能暂未显示，故本版不能声称严格无损的事件重放。后续需将服务端快照水位与 `session.events.since` 协调，不能把本地接收次序当作服务端事件序号。

## 输入栏模型选择

发送按钮左侧使用原生菜单，按提供商分组；只展示已配置提供商的模型，标记当前选择并禁用服务标记不可用的模型。列表和状态按服务、角色、持久会话隔离，旧请求不能覆盖切换后的模型状态。未连接、只读、角色运行中或状态不确定时禁止切换；切换请求期间禁止同角色发送。切换失败保留原模型和草稿，菜单显示错误并支持刷新。请求超时不会自动重发。

尚未创建会话时，选择模型先调用 `session.create`，将草稿移入新会话，然后执行会话级 `config.set`；不会向模型发送聊天消息，也不会写角色默认模型。此流程对照基线源码 `tui_gateway/methods_complete.py` 的 `model.options` 和 `methods_config_set.py` 的模型 setter。真实服务已验证模型列表；切换、确认和失败行为通过模拟服务集成测试验证。

`config.set` 的模型字符串由服务端按空白拆分，名称不加 shell 引号；引号会被当作提供商 ID 的一部分。模拟服务采用相同规则，并通过拒绝带引号的提供商名称的回归用例验证。

## 设置页模型配置（主模型与 Fallback）

设置页的「模型设置」标签提供全局主模型与 fallback 模型链配置，对照官方 Web 端契约实现：

| 项 | 读 | 写 |
| --- | --- | --- |
| 主模型 | `model.options`（不带 `session_id`）返回当前 `model/provider` | `POST /api/model/set`，body `{scope: "main", provider, model, profile}` |
| Fallback 链 | `GET /api/config?profile=…` 返回 `fallback_providers: [{provider, model, …}]` | `PUT /api/config`，body `{profile, config: {fallback_providers: [{provider, model}, …]}}`（空数组清除） |

主模型写入服务端 `model.default`/`model.provider`，对新会话生效；fallback 通过 `PUT /api/config` 写入顶层 `fallback_providers` 数组（官方 `FallbackModelsField` 同款），客户端支持添加、移除与重排。写入失败保留原值并提示；旧服务不支持时同样优雅降级。

## Bot Screen 扩展

桌面契约单独对照官方 revision [`8f817911723e3ec13e7f47fc022fdcc9e2149354`](https://github.com/NousResearch/hermes-agent/tree/8f817911723e3ec13e7f47fc022fdcc9e2149354)。源码依据为 `tui_gateway/methods_display.py`、`hermes_cli/web_routers/display.py`、`tools/bot_desktop/{runtime,lease}.py` 及 `apps/desktop/src/plugins/hermes-bots/screen-pane.tsx`。这不改变此前聊天协议基线，也不等于已验证真实服务运行此 revision。

| 方法 | 参数与返回 |
| --- | --- |
| `display.status` | `profile`；返回 `profile_key`、`supported`、`installed`、`running`、`missing`、`geometry`、`placement`、`blocker`、`install_command`、`lease` |
| `display.start` | `profile`；返回完整状态，不自动安装包 |
| `display.stop` | `profile`；有人工控制权时拒绝，客户端先交还本人 lease；不传 `force` |
| `display.observe` | `profile`，同 RPC transport 重建桌面流时可加 `viewer_id`；返回完整状态与 `ticket`、`path=/api/display/ws`、服务签发的 `viewer_id` |
| `display.lease.acquire` | `profile`, `viewer_id`, `reason`；返回 `lease`；替换另人控制权必须经过界面明确确认 |
| `display.lease.release` | `profile`, `viewer_id`；仅释放本人，不传 `force`；返回 `lease` |

观看 socket 使用 `ws(s)://<服务及代理前缀>/api/display/ws?display_ticket=…`。票据是通过已有认证 RPC 获取的 30 秒单次票据；不能把 `/api/auth/ws-ticket` 的主连接票据当成桌面票据。网关给出的路径只接受固定 endpoint，不能指定其他主机；URLQueryItem 负责票据编码。长期 token 不传给 WebView。

`lease.holder` 为 `agent` 或 `human`；`viewer_hash` 是服务签发的 viewer ID 的 SHA-256 前 12 位。客户端用 hash 判断本人控制权，不从公开 `lease.viewer_id` 获取能力（官方公开值为 null）。控制权事件是全局 `event`，`params.type=display.lease`，`payload={profile_key,lease}`，不依赖聊天的 `session_id`；`profile_key` 是不透明的 home 身份，不能假设等于 profile 名称。

状态按 `(service, profile)` 缓存。面板打开时每 10 秒查询运行状态；关闭时不轮询。观看流断开后尝试重新获取单次票据；握手超过 15 秒按失败处理。接管/启动等变更请求不自动重试。迟到接管的明确成功结果会用原 viewer 能力补偿交还；未知结果留下可关闭的控制权提醒，成功状态查询不会隐藏它。

同一 RPC transport 的观看流重连可以保留 viewer 身份。RPC 断线后 viewer 需重新签发，旧 human lease 仍由服务保留；用户需明确确认「接管」恢复控制权，再交还。不自动用 `force` 清理旧 lease。切换 profile 或服务、关闭面板/主窗口、正常退出会尝试释放本人控制权；退出最多等待 3 秒，超时不声称释放成功。

显示层是原生 SwiftUI 外壳和 WKWebView 的本地 `hermes-botscreen://viewer/` 资源。noVNC 1.6.0 及 pako 固定版本离线打包，许可证和下载校验在 `Resources/BotScreen/VENDOR.md`。页面只加载本地模块，禁止外部导航和来自其他 frame/origin 的消息；票据 URL 不写日志，显示错误不包含 WebSocket 的原始地址。


## 输入框附件

可以从 Finder 将文件拖入输入框，或通过 ⌘V 和系统粘贴命令添加附件。文件 URL 优先于同一剪贴板或拖放项的文字表示。剪贴板 PNG 直接使用，TIFF 转为 PNG。附件会显示在输入框上方，保留已输入的文字。附件列表提供图片缩略图、文件名、大小与移除按钮，支持只发附件。单文件上限 10 MB，每份草稿最多 8 个附件、合计 32 MB。一次拖放或粘贴中有文件夹时，整批拒绝并显示错误。

附件字节在添加时复制到内存，按 `(service, profile, storedID?)` 隔离，切换会话可以取回，创建会话或选择模型创建会话时一同迁移。未发送附件不跨应用重启保存。发送前先创建/恢复会话，再逐项调用：

- 图片：`image.attach_bytes {profile, session_id: runtimeID, filename, content_base64}`。要求响应 `attached=true` 和 `path`。旧版 TUI 服务将图片加入下一轮多模态输入；新版 Gateway 响应另带 `mime`，只暂存字节，客户端必须在随后的 `prompt.submit` 中携带 `attachments: [{path, mime}]` 才会提交图片。仅使用服务返回的路径与 MIME，不将本机路径写入消息充当图片。旧版支持 PNG/JPEG/GIF/WebP/BMP，新版 Gateway 支持 PNG/JPEG/GIF/WebP；其他格式的文件走普通文件附件。
- 文件（含 PDF）：`file.attach {profile, session_id: runtimeID, name, data_url}`。要求响应 `attached=true` 和 `ref_text`；把服务返回的 `@file:` 引用追加到消息正文，不把本机路径当作远程路径。
- 全部附件确认后调用普通 `prompt.submit`。带附件时等待当前回复结束后才允许发送，避免与 `session.steer` 的文字补充混用。上传部分失败时保留文字与附件，已确认暂存的图片通过 `image.detach {profile, session_id, path}` 清理；上传/清理结果不确定时标记会话状态待确认，不自动重发。
- 聊天记录将消息末尾的图片标记和 `@file:` 引用显示为附件卡片。刚发送的图片使用内存中的小缩略图。只有历史文件名时，卡片显示文件名和类型图标。

方法契约对照官方 [methods_prompt.py](https://github.com/NousResearch/hermes-agent/blob/c57331677d7fc46298a7159cf3a650853f0966c5/tui_gateway/methods_prompt.py) 的 `image.attach_bytes`、`file.attach`、`image.detach`；新版另对照部署 revision `b200f5bc60e31588ba2cb60e288029c4a54ba5fa` 的 `gateway/session_images.py`、`gateway/session_ingress_media.py` 与 `gateway/session_controls.py`。新版暂存图片未绑定会话，无需在提交前失败时调用旧版 `image.detach`。服务不支持附件方法时显示错误并保留草稿，不回退为发送本机路径。模拟服务验证不等于真实服务的文件处理或模型视觉能力验收。
