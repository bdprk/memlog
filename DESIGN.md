# memlog — 本地优先长期记忆引擎（AE 语言实现）

## 1. 架构概览
`memlog` 是面向 AI 编码代理的独立、本地优先长期记忆引擎，以 **L2 原始对话与事件日志** 为唯一权威源，支持跨 Agent（Pi、Claude Code、Codex 等）共享，通过 CLI 与 MCP stdio 对外服务。

### 三层数据模型
- **L0（高频画像与约束）**：`<data_dir>/l0/global.md` 与 `<data_dir>/l0/projects/<project_key>.md`，纯 Markdown，人工可读可编辑。
- **L1（可重建多维索引，无摘要）**：`<data_dir>/l1/index.dat`（纯文本/行式倒排索引 + 文档元数据 + Git `stale` 标记），随时可从 L2 全量重建。
- **L2（原始对话与事件日志）**：`<data_dir>/l2/events.jsonl`（只追加标准事件流）+ `<data_dir>/l2/offsets.json`（外部 Agent 日志增量采集偏移量）。

### 三态生命周期
- **活跃期（Active）**：L0/L1 只读，L2 实时追加。
- **浅层睡眠（Shallow Sleep，零 LLM）**：增量扫描 L2 更新 L1 倒排索引，调用 `git` 检查关联文件变更并标记 `stale`。
- **深层睡眠（Deep Sleep）**：检测 L0 重复/失效文件引用，压缩重建 L1 索引，按时间/访问频次调整降权系数（永不删除或改写 L2）。

## 2. 目录结构与模块契约
```text
D:\用户\trevv\桌面\memlog\
  DESIGN.md
  src/
    main.ae          # CLI 入口（init / ingest / record / search / read / profile / sleep / eval / mcp-serve）
    types.ae         # 核心数据结构与常量（Event, SearchHit, EvalMetrics 等）
    tokenizer.ae     # 中文 Bigram/Trigram + 英文 camelCase/snake_case + 路径混合分词器
    index.ae         # 倒排索引、BM25 打分、时间衰减、stale 降权、磁盘读写
    store.ae         # L2 Append-Only JSONL 读写、前后 N 轮上下文窗口预算截取（read_context）
    ingest.ae        # 外部日志增量采集（pi JSONL 适配器 + 偏移量持久化）
    profile.ae       # L0 全局/项目 Markdown 画像读写
    sleep.ae         # 浅层睡眠（增量索引 + Git stale 检测）与深层睡眠（L0 体检 + L1 压缩重建）
    eval.ae          # 离线基准评估（Recall@5/10, MRR, nDCG@10, Token 预算效率, Stale 准确率, 延迟）
    mcp.ae           # MCP JSON-RPC 2.0 over stdio 服务（暴露 4 个核心工具）
  eval/
    sessions/        # 脱敏基准测试会话 JSONL（中英混合、代码标识符、过时文件、多项目）
    golden.jsonl     # 基准评测 Query 与标准答案标注
  tests/             # 集成测试脚本
```

## 3. 标准 L2 事件格式（JSONL 每行一条）
```json
{"id":"evt_001","session_id":"sess_01","project_root":"/repo/a","timestamp":1734940000,"role":"user","content":"...","tool_name":"","touched_files":"src/main.ae,src/index.ae","weight":1.0}
```
- `id`: 事件唯一 ID
- `session_id`: 所属会话 ID
- `project_root`: 归属项目根目录（Git 根，兼容 Worktree）
- `timestamp`: Unix 秒级时间戳
- `role`: `user` | `assistant` | `tool` | `decision`
- `content`: 原始文本内容（无损）
- `tool_name`: 工具名（非工具事件为空）
- `touched_files`: 逗号分隔的涉及文件路径
- `weight`: 权重（普通事件 `1.0`，显式 `record` 决策事件 `1.5`）

## 4. MCP 工具契约
1. `memory_profile_get(project_root)` / `memory_profile_update(project_root, content)`
2. `memory_search(query, project_root, file_filter, limit)`
3. `memory_read_context(session_id, event_id, window_before, window_after, max_bytes)`
4. `memory_record(project_root, content, touched_files)`

## 5. AE 1.0.2 编码约束
- 编译器路径：`D:\用户\trevv\桌面\ae\ae\target\debug\ae.exe`
- 标准库路径：通过相对路径或 `use "D:/用户/trevv/桌面/ae/ae/std/std/..."` 引用（如 `json_read.ae`、`json_builder.ae`）。
- 遵循线性控制流、强类型、无 Mock，所有模块需通过真实 `ae` 编译与集成测试验证。
