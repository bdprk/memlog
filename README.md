# memlog

本地优先（Local-First）、Agent 无关的长期记忆引擎，使用 [AE](https://github.com/trevv731-hue/ae) 1.0.2 原生语言实现。

## 核心设计
- **L0（高频画像与约束）**：`l0/global.md` 与 `l0/projects/<key>.md`，纯 Markdown，人工可读可编辑。
- **L1（可重建多维索引，无摘要）**：中文 Bigram/Trigram + 英文/代码 `camelCase`/`snake_case` 混合分词，BM25 排序 + 时间衰减 + Git `stale` 降权。
- **L2（原始对话与事件日志）**：Append-Only `events.jsonl` 作为唯一权威源，支持外部 Agent 日志增量采集（内置 `pi` JSONL 适配器）与带字节预算的上下文窗口回溯。
- **三态生命周期**：活跃期只读/追加；浅层睡眠零 LLM 增量索引与 Git `stale` 检测；深层睡眠 L0 重复规则与失效路径体检。
- **离线评估（Eval）**：内置 `eval` 命令与标注基准集，持续量化 `Recall@5`、`Recall@10`、`MRR`、`nDCG@10`、`stale_accuracy`。

## 构建与运行

```powershell
ae build src\main.ae -o memlog.exe
.\memlog.exe eval
.\memlog.exe init
.\memlog.exe ingest --source "$env:USERPROFILE\.pi\agent\sessions"
.\memlog.exe search --query "中文分词"
.\memlog.exe sleep --mode shallow
.\memlog.exe mcp-serve
```
