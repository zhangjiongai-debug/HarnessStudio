<p align="center"><img src="Resources/AppIcon-1024.png" width="128" alt="HarnessStudio" /></p>

# HarnessStudio

原生 macOS 通用智能体。

## 构建与测试

```bash
./scripts/run_tests.sh     # 用 swiftc 编译 Sources/Core + Tests/CoreTests.swift 并运行
./scripts/build_app.sh     # 生成 dist/HarnessStudio.app（arm64 + x86_64 通用二进制；本地默认 ad-hoc 签名，发布版用固定自签名证书）
./scripts/create_dmg.sh    # 生成 dist/HarnessStudio.dmg
```

需要 Xcode 或完整的 Command Line Tools（macOS 14+）。构建时会自动下载 Sparkle 2 到 `.build/`（不进仓库）。

应用**没有 Developer ID，也不会公证**。发布版由 GitHub Actions 用一张**固定的自签名代码签名证书**（`HarnessStudio Self-Signed`）签名，所以每个版本的代码身份（指定要求）都一样：`identifier "com.harnessstudio.app" and certificate leaf = H"证书哈希"`。这样钥匙串里 API 密钥的「始终允许」在更新后不会再被重新询问。本地 `./scripts/build_app.sh` 不带证书时是 ad-hoc 签名，仅供自己调试。

别人第一次安装时，若提示无法验证开发者，请在 Finder 中选中应用或安装包，右键 →「打开」，再确认打开。装好以后可以用应用菜单里的「检查更新…」升级。

**从旧版（ad-hoc）升到第一个固定证书版本时**，钥匙串会再询问一次 `com.harnessstudio.app.apikey`：输入登录密码并点「始终允许」，以后更新就不会再弹。

## 发布新版本

一条命令：提高版本号并推送 `v*` 标签。构建、签名和上传都在 GitHub Actions 里完成。

```bash
./scripts/release.sh 1.0.1
```

不写版本号时，会在当前版本上把末位加一。脚本会提交版本号变更（如有）并推送标签；`master` 若需要先开 Pull Request，标签仍会推上去，Actions 按这个标签打包。

更新源（公开可访问，不必登录）：

`https://github.com/zhangjiongai-debug/HarnessStudio/releases/latest/download/appcast.xml`

`appcast.xml` 作为 Release 附件上传，不必推到 `master`。

Sparkle 的 **EdDSA 私钥只存在仓库的 GitHub Actions 密钥 `SPARKLE_PRIVATE_KEY`**，不进仓库，也不放在本机钥匙串。公钥写在 `Resources/Info.plist` 的 `SUPublicEDKey`。

仓库里还有两个与签名有关的 Actions 密钥：

- `MACOS_CERT_P12`：自签名证书（含私钥）的 `.p12`，base64 编码。
- `MACOS_CERT_PASSWORD`：这个 `.p12` 的密码。

工作流会在 macOS 运行器上建临时钥匙串、导入证书、按「由内到外」签名（Sparkle 的 XPC 服务、Autoupdate、Updater.app、Sparkle.framework，最后是应用本体），固定指定要求，核对后再打 DMG，结束时删除临时钥匙串。证书有效期到 **2036-11-30**。本机备份（不在任何 git 仓库里，权限 600）：`~/Documents/HarnessStudio-signing-backup/`。证书一旦更换，钥匙串的「始终允许」需要重新授权一次。

不启用 Hardened Runtime：它的库验证需要 Team ID，自签名证书没有，会让 Sparkle 无法加载。

更换公钥之后，已经安装的、仍带着旧公钥的版本无法通过「检查更新…」升到新密钥签发的版本，需要重新下载并打开新的 `HarnessStudio.dmg`。

## 模型兼容

- **OpenAI 兼容 Chat Completions**（DeepSeek、通义千问、Kimi、智谱 GLM、Ollama、OpenAI…）：`tools`/`tool_calls`，SSE 流式，`reasoning_content` 回传，参数为字符串或对象都能解析，服务端忽略 `stream` 时自动按普通 JSON 解析。
- **OpenAI Responses**（`/v1/responses`：GPT-4.1、GPT-5、Codex、o3、o4-mini 等）：`instructions` + `input`（`function_call` / `function_call_output` / `input_image`）、扁平 `tools`、`max_output_tokens`，SSE 事件流（`response.output_text.delta`、`response.reasoning_summary_text.delta`、`response.function_call_arguments.delta` 等）与非流式 JSON 双模式。
- **Anthropic Messages 原生**：`tool_use`/`tool_result` 内容块，SSE 事件（`input_json_delta` 等），自动合并相邻同角色消息。
- **图片输入**：输入框可粘贴、拖入或选择图片；图片存到 `attachments/`（长边缩到 1568px 以内），消息里只存引用，发送时再编码（Anthropic 用 `image` 块，OpenAI 兼容用 `image_url`）。默认允许发送图片，仅对按名称识别出的纯文本模型禁用。
- 设置里可配置多个模型（Base URL、模型名、流式、温度、额外请求头、`max_completion_tokens`），API 密钥只存钥匙串。目标评估器可指定单独的模型。

## 17 个机制对应

| 课 | 机制 | 实现 |
|---|---|---|
| s01 | 智能体循环 + bash | `AgentRunner.run`、`ShellRunner`（zsh 登录 shell，超时，输出截断） |
| s02 | 工具注册分发 | `ToolRegistry`；read_file / write_file / edit_file / glob |
| s03 | 权限 | `PermissionPolicy`：禁止列表 → 规则（工作区外路径、破坏性命令、首次 MCP 调用）→ 人工审批；三种模式 |
| s04 | 钩子 | `HookBus`：UserPromptSubmit / PreToolUse / PostToolUse / Stop；权限、日志、大输出落盘都是钩子；另有用户自定义 shell 钩子（设置 → 钩子，`hooks.json`，退出码 2 拦截、JSON 可改写输入/输出/注入上下文）|
| s05 | 待办计划 | `todo_write`，同时只允许一个 in_progress，3 轮未更新自动提醒 |
| s06 | 子智能体 | `task` 工具：全新消息列表、受限工具集、只把总结返回父对话 |
| s07 | 技能 | `skills/<名>/SKILL.md`（工作区 + 全局），系统提示只放清单，`load_skill` 按需展开 |
| s08 | 上下文压缩 | 大结果落盘预览 → 归档中段 → 旧结果微压缩 → 再压 → 摘要；`compact` 工具；prompt 过长时被动压缩并重试 |
| s09 | 记忆 | `.memory/`：调用前模型挑选相关记忆（失败用关键词），回合后提取持久记忆，超过阈值自动整合（失败回滚） |
| s10 | 任务图 | `.tasks/task_xxxxxxxx.json`，依赖、环检测、认领/完成、解锁 |
| s11 | 后台任务 | `bash(run_in_background)`，按发起会话隔离投递 `<background-results>`，完成后精准唤醒原会话 |
| s12 | 定时 | 5 段 cron，持久化 `.scheduled_tasks.json`；支持 `isolated`（默认独立新上下文运行，记录 `.runtime/cron_runs.json`）与 `session`（回投绑定会话）双模式 |
| s13 | 团队 | 常驻队友、邮箱、自动认领可开始的任务、任务绑定工作树（git worktree，非仓库时用独立目录）、停止请求、计划审批协议（`request_plan` / `submit_plan` / `review_plan`，未批准前队友不能改文件或执行命令，团队/审批面板里可批准或驳回）|
| s14 | MCP | stdio JSON-RPC 客户端（initialize / tools/list 分页 / tools/call），工具以 `mcp__服务__工具` 并入同一工具池；`connect_mcp` |
| s15 | 统一外壳 | `Harness` 持有所有机制，一个主循环 |
| s16 | 工作流 | `workflows/*.json`（阶段、并行、forEach 扇出、模板），日志 `.runtime/*.journal.jsonl`，按断点续跑；参数缺失/截断/超长会明确报错，中断的运行可续跑 |
| s17 | 目标循环 | `/goal 条件`，独立无工具评估器在每次停下时判断；未达成继续，不可能或达上限时停 |

## 数据位置

- 配置与会话：`~/Library/Application Support/HarnessStudio/`（若只有旧的 `Harness Studio` 或 `Agent Studio` 目录，首次启动会复制过来；`Agent Studio` 原目录会保留）
- 工作区（统一托管在 `~/HarnessStudio/workspaces/<名称>`，默认工作区为 `default`，旧版 `~/HarnessStudio/workspace` 首次启动自动迁移至 `default`；侧边栏自动列出全部工作区、支持一键切换与折叠、`+` 号输入名称即可新建；每个会话绑定所属工作区，切换工作区不中断后台任务与定时任务）：`.tasks/ .memory/ .transcripts/ .task_outputs/ .mailboxes/ .worktrees/ .runtime/ skills/ workflows/ .scheduled_tasks.json`

## 目录

```
Sources/Core   与界面无关的核心（可单独编译测试）
Sources/App    SwiftUI 界面
Tests          CoreTests.swift（模拟模型驱动的单元/集成测试）
scripts        build_app.sh / sign_app.sh / create_dmg.sh / run_tests.sh / release.sh
.github        Release 工作流（推送 v* 标签后自动发布）
```
