# HarnessStudio

原生 macOS（SwiftUI）编程智能体，按 [shareAI-lab/learn-claude-code](https://github.com/shareAI-lab/learn-claude-code)（MIT）的 17 课机制实现。

## 构建与测试

```bash
./scripts/run_tests.sh     # 用 swiftc 编译 Sources/Core + Tests/CoreTests.swift 并运行
./scripts/build_app.sh     # 生成 dist/HarnessStudio.app（arm64 + x86_64 通用二进制，ad-hoc 签名）
./scripts/create_dmg.sh    # 生成 dist/HarnessStudio.dmg
```

需要 Xcode 或完整的 Command Line Tools（macOS 14+）。构建时会自动下载 Sparkle 2 到 `.build/`（不进仓库）。

应用是 **ad-hoc（自签名）**，没有 Developer ID，也不会公证。别人第一次安装时，若提示无法验证开发者，请在 Finder 中选中应用或安装包，右键 →「打开」，再确认打开。装好以后可以用应用菜单里的「检查更新…」升级。

## 发布新版本

一条命令（会提高版本号、构建通用应用和 DMG、用钥匙串里的 Sparkle 私钥签名，并创建一个 GitHub Release，上传 `HarnessStudio.dmg` 和 `appcast.xml`）：

```bash
./scripts/release.sh 1.0.1
```

不写版本号时，会在当前版本上把末位加一。更新源是：

`https://github.com/zhangjiongai-debug/HarnessStudio/releases/latest/download/appcast.xml`

这个地址公开可访问，不必登录。`appcast.xml` 作为 Release 附件上传，不必推到 `master`（`master` 需要先开 Pull Request 再合并）。

Sparkle 的 **EdDSA 私钥只存在本机登录钥匙串**里（账户名 `com.harnessstudio.app`），不会进仓库。公钥写在 `Resources/Info.plist` 的 `SUPublicEDKey`。换机器发布前，需要先把私钥导入那台机器的钥匙串：

```bash
.build/Sparkle-dist/bin/generate_keys --account com.harnessstudio.app -x sparkle-private.key   # 在已有密钥的电脑上导出（文件不要提交）
.build/Sparkle-dist/bin/generate_keys --account com.harnessstudio.app -f sparkle-private.key   # 在新电脑上导入
```

## 模型兼容

- **OpenAI 兼容 Chat Completions**（DeepSeek、通义千问、Kimi、智谱 GLM、Ollama、OpenAI…）：`tools`/`tool_calls`，SSE 流式，`reasoning_content` 回传，参数为字符串或对象都能解析，服务端忽略 `stream` 时自动按普通 JSON 解析。
- **Anthropic Messages 原生**：`tool_use`/`tool_result` 内容块，SSE 事件（`input_json_delta` 等），自动合并相邻同角色消息。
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
| s11 | 后台任务 | `bash(run_in_background)`，完成后在下一次模型调用前注入 `<background-results>`，可自动唤醒 |
| s12 | 定时 | 5 段 cron，持久化 `.scheduled_tasks.json`，到点把提示送进会话 |
| s13 | 团队 | 常驻队友、邮箱、自动认领可开始的任务、任务绑定工作树（git worktree，非仓库时用独立目录）、停止请求、计划审批协议（`request_plan` / `submit_plan` / `review_plan`，未批准前队友不能改文件或执行命令，团队/审批面板里可批准或驳回）|
| s14 | MCP | stdio JSON-RPC 客户端（initialize / tools/list 分页 / tools/call），工具以 `mcp__服务__工具` 并入同一工具池；`connect_mcp` |
| s15 | 统一外壳 | `Harness` 持有所有机制，一个主循环 |
| s16 | 工作流 | `workflows/*.json`（阶段、并行、forEach 扇出、模板），日志 `.runtime/*.journal.jsonl`，按断点续跑；内置 review-changes |
| s17 | 目标循环 | `/goal 条件`，独立无工具评估器在每次停下时判断；未达成继续，不可能或达上限时停 |

## 数据位置

- 配置与会话：`~/Library/Application Support/HarnessStudio/`（若只有旧的 `Harness Studio` 或 `Agent Studio` 目录，首次启动会复制过来；`Agent Studio` 原目录会保留）
- 工作区（默认 `~/HarnessStudio/workspace`）：`.tasks/ .memory/ .transcripts/ .task_outputs/ .mailboxes/ .worktrees/ .runtime/ skills/ workflows/ .scheduled_tasks.json`

## 目录

```
Sources/Core   与界面无关的核心（可单独编译测试）
Sources/App    SwiftUI 界面
Tests          CoreTests.swift（模拟模型驱动的单元/集成测试）
scripts        build_app.sh / create_dmg.sh / run_tests.sh
```
