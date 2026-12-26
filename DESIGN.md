# memlog 设计说明（AE 1.0.2 原生实现）

## 1. 产品目标与不变量

`memlog` 是面向编码 Agent 的本地优先长期记忆引擎。它不依赖远程服务，也不绑定单一 Agent，编译产物为单二进制 `memlog.exe`。

系统必须始终满足以下不变量：

1. **L2 是唯一权威源**：`<data_dir>/l2/events.jsonl` 只追加，永不删除、截断或改写；任何睡眠、索引和导出流程都不得修改既有字节。
2. **L1 无摘要且可重建**：L1 只保存分词倒排索引、事件元数据、时间与 `stale` 状态，不保存有损摘要；删除 L1 后可从 L2 全量重建。
3. **L0 人工可读可编辑**：画像与约束使用纯 Markdown，不将机器专用状态混入 L0。
4. **全程 AE 原生**：业务逻辑只使用 AE 1.0.2 语法与本地 AE 标准库。
5. **Eval 门槛不可回退**：`recall@5 >= 0.96`、`recall@10 == 1.0`、`mrr >= 0.97`、`ndcg@10 >= 0.95`、`stale_acc == 1.0`。
6. **诊断只读**：`doctor --deep` 仅读取 L0/L1/L2 与 `offsets.json`，不得修改任何状态文件；`explain` 与 `search` 必须共用同一评分核。

## 2. 三层数据模型

### L0：画像与约束

- 全局画像：`<data_dir>/l0/global.md`
- 项目画像：`<data_dir>/l0/projects/<project_key>.md`
- 默认预算：单文件 200 行，可通过 `--max-lines` 覆盖检查阈值。
- 健康检查：超预算行数、重复规则行、失效文件引用。

### L1：可重建索引

- 主检索索引：`<data_dir>/l1/segments/`（manifest + 分段，搜索/explain 的快速路径）；`<data_dir>/l1/index.dat` 为逐事件元数据/stale 存储（status/doctor/回退路径使用）
- 睡眠状态：`<data_dir>/l1/sleep_state.json`
- 睡眠锁：`<data_dir>/l1/sleep.lock` 与进程级 `sleep.lock.guard`
- 检索信号：中英日朝与代码混合分词（下划线 `snake_case` 标识符作为完整原子词项保留）、BM25、idf 加权查询覆盖率、完整标识符加权、时间衰减、Git `stale` 降权。
- `IndexedDoc` 记录只读元字段 `role`、`raw_weight`、`content_len`，用于从单一评分核 `explain_score_doc` 同时输出 `index_search` 命中分数与 `index_explain` 逐项拆解，保证评分公式单一真源。
- 评分公式：`bm25_raw * effective_weight * coverage_factor * stale_factor * superseded_factor * decay_factor`：
  - `effective_weight = prior_weight_factor(raw_weight) * role_factor * tool_len_factor`，其中 `prior_weight_factor(w) = 1 + (w - 1) * 0.5`（缓和人工权重先验，避免 1.5 倍决策先验压过精确多词项匹配），`role_factor` 为 decision `1.04` / user `1.03` / 其他 `1.0`，长工具输出 `tool_len_factor` 介于 `0.60` 与 `1.0`；
  - `coverage_factor = 1 + matched_idf / total_idf`（查询去重词项的 idf 加权命中覆盖率加成，`explain` 逐项展示）；
  - 词项权重：完整 snake_case 标识符（含 `_`）采用 `2.5` 精确标识符权重，普通 ASCII 词项为 `1.0`，CJK 2-gram/3-gram 分别为 `0.45`/`0.25` 平衡重叠 n-gram 膨胀；
  - `stale_factor = 0.45`（stale 时）或 `1.0`，`superseded_factor = 0.20`（被取代决策，支持 A→B→C 链式标记）或 `1.0`，`decay_factor = 1/(1 + age_days * 0.005)`；已撤回事件（`retract`）在索引过滤阶段直接排除。
- `project_root` 在 `record`（CLI 与 MCP）、`search`、`explain` 与 `eval` 加载/查询边界统一走 `normalize_project_root`：斜杠/反斜杠、`.`/`..`、尾斜杠归一化，真实存在的 Git worktree 目录解析到主仓库根。
- 倒排与候选预筛：`MemoryIndex` 使用整数键 `term_ids: Map[string, i64]` + `postings: Map[i64, i64]`（键 `tid * 2^32 + doc_id`）+ `df_map: Map[i64, i64]` + `inv_head_map/inv_doc/inv_next` 倒排链表，`index_search`/`index_explain` 先经倒排查出含至少一个查询词项的候选文档再调用 `explain_score_doc`，结果集合与逐项得分与原全量扫描完全一致。
- L1 分段持久化（`src/l1shards.ae` + `src/l1meta.ae`）：
  - `<data_dir>/l1/segments/seg_XXXXXXXX.jsonl`：按 L2 时间/追加顺序分段的预分词文档流，每行一个文档（`tk` 为空格分隔 token 列表，原生 `split` 加载，避免嵌套 JSON 数组解析）或撤回标记（`{"k":"r","id":...}`）。
  - `<data_dir>/l1/segments/manifest.json`：原子提交清单（`indexed_l2_count` 已覆盖的 L2 有效事件数、`indexed_l2_bytes` 已覆盖的 L2 字节水位、`next_seq`、`segs` 活跃段列表）。
  - `<data_dir>/l1/events_meta.tsv`：轻量事件元数据（TSV），供浅层睡眠 O(delta) 会话统计/陈旧标记计算；`l1/sessions.txt` 会话缓存；`l1/stale_ids.txt` 当前 stale 事件 ID 集合（段加载权威 stale 来源）。
  - 浅层睡眠：读取 manifest 水位后的 L2 尾部字节，仅解析新增事件，**追加一个新段文件**并原子更新 manifest/meta/sessions/stale_ids，不重写既有段；`l1/index.dat` 仅追加新事件与 stale 变化行。
  - 深层睡眠：执行 Compaction，将全部事件重写为每段 ≤4096 行的合并段，原子提交新 manifest 后删除 `l1/segments/` 内未被引用的旧段文件；同时重建 meta/sessions/stale_ids。
  - 搜索与 `explain` 共用 `l1_segments_build_index` 只读加载活跃段并补齐未睡眠的 L2 尾部，结果与全量 L2 重建一致；无段时回退到 `l1/index_cache.jsonl`（`search`）或全量 L2 重建（`explain`）。分段加载路径下 `search` 与 `explain` 均不写任何 L1/L0/L2 文件。
- L2 追加写入通过 `events.jsonl.lock` 排他锁保证并发安全；`ingest` 入口另持阻塞式 `l2/ingest.lock`，串行化「读 offset → 追加 L2 → 写 offset」全程，避免多进程同时摄入同一源时重复追加（进程死亡时锁由 OS 自动释放）。

### L2：原始事件流

- 事件日志：`<data_dir>/l2/events.jsonl`
- 采集偏移：`<data_dir>/l2/offsets.json`

每行是一个规范化事件：

```json
{"id":"evt_001","session_id":"sess_01","project_root":"D:/repo/demo","timestamp":1734940000,"role":"user","content":"...","tool_name":"","touched_files":"src/main.ae,src/index.ae","weight":1.0}
```

字段语义：

- `id`：事件唯一标识。
- `session_id`：来源会话标识。
- `project_root`：规范化项目根路径；采集时解析 Git worktree 主仓库根。
- `timestamp`：Unix 秒。
- `role`：`user`、`assistant`、`tool` 或 `decision`。
- `content`：原始内容。
- `tool_name`：工具名，非工具事件为空。
- `touched_files`：逗号分隔文件路径。
- `weight`：普通事件 `1.0`，显式决策默认 `1.5`。

## 3. 三态生命周期

### 活跃期

CLI 与 MCP 只执行读取、检索或向 L2 追加事件；不会隐式重建索引或改写 L0。

### 浅层睡眠

零 LLM。读取 L2 新增事件，增量写入 L1；对关联文件执行 Git `stale` 检测并更新索引标记。浅层睡眠不重写 L2。

### 深层睡眠

零 LLM。执行 L0 行数预算、重复规则和失效引用检查，然后从 L2 全量压缩重建 L1（含段合并 Compaction），同时更新 `stale` 标记。深层睡眠保持 L2 字节不变。

可选 L0 维护建议模式：`sleep --deep --apply`（或 `sleep --auto --force --apply`）在深层睡眠后生成**待审统一 diff**（仅输出，绝不静默修改 L0/L1/L2）：

- 重复规则清理：按 `sleep_rule_key` 保留首次出现，后续重复规则行在 diff 中以 `-` 提案删除。
- 失效文件引用清理：仅当规则行只包含失效路径 token（无剩余正文）时提案整行删除；包含正文的失效引用行保留为 diff 上下文，并在 `[l0-review]` / `l0_apply_notes` 中列出文件、行号、引用与原因供人工确认。
- diff 为单 hunk 统一格式（`--- a/<relative>` / `+++ b/<relative>` / `@@ -1,N +1,M @@`），可直接保存后人工审阅或 `git apply`；`sleep --deep --apply --json` 输出 `l0_apply`、`l0_apply_suggestions`、`l0_apply_files`、`l0_apply_duplicates_removed`、`l0_apply_broken_removed`、`l0_apply_manual_review`、`l0_apply_diff`、`l0_apply_notes`。
- 未传 `--apply` 时保持原行为，所有 `l0_apply*` 字段为默认空值；`--apply` 在非 deep 模式不执行。

### 门控自动睡眠

`sleep --auto` 读取 `l2/events.jsonl` 与 `l1/sleep_state.json`：

1. L2 有新增事件时执行浅层睡眠。
2. 距 `last_deep_ts` 超过 24 小时，且相较 `last_session_count` 新增会话数至少为 3 时执行深层睡眠。
3. `--force` 强制深层睡眠。
4. 不满足条件时安全跳过并输出原因与当前状态。

睡眠使用 `sleep.lock.guard` 的内核字节区间锁实现跨进程互斥，`sleep.lock` 保存时间戳与 token 供状态展示；超过默认 600 秒的陈旧锁会在下次运行时自动恢复。

## 4. 多 Agent 增量采集

`src/ingest.ae` 对外提供统一入口，支持 `pi`、`claude`、`codex`、`jsonl` 与 `auto`：

- **Pi**：保持原有 JSONL 适配器兼容。
- **Claude Code**：识别 `user`、`assistant`、`tool_use`、`tool_result`，提取消息正文与文件路径。
- **Codex**：识别 `session_meta`、`response_item`、`event_msg`、消息与工具调用，支持跨增量行的工具调用关联。
- **Auto**：按 JSONL 行结构识别来源；无法识别时使用通用 JSONL 规范化。

`--source` 支持单文件或递归目录扫描。采集进度按来源文件记录在 `l2/offsets.json`，再次运行时仅读取新增字节；目录中未变化文件计入跳过。`project_root` 统一使用正斜杠、折叠重复分隔符、去除尾斜杠，并在检测到 Git worktree 时解析到主仓库根。

## 5. 健康诊断

`status` 与 `doctor` 共用 `src/status.ae` 的 `StatusSummary`，输出：

- L0/L1/L2 路径及存在性；
- L2 总事件数、会话数、项目数；
- L1 已索引事件数、未索引事件数、索引新鲜度、`stale` 数量与占比；
- L0 最大行数、预算、超限文件、重复规则、失效引用；
- 睡眠状态、锁状态与时间戳；
- 告警与可执行建议。

两者均支持文本与 `--json`。`doctor` 额外展示建议项，便于自动化与人工排障。

### 深度体检：`doctor --deep`

`src/doctor.ae` 在 `StatusSummary` 之上追加只读诊断，`doctor --deep [--json]` 输出 `deep` 区段：

- **L2 JSONL 逐行体检**：对原始 `read_text` 按 `find(..., "\n")` 扫描（不依赖会剥离 CRLF 的 `lines()`），精确记录 1-based `line` 与字节 `byte_offset`；检测 `invalid_json`、`missing_required_field`、`invalid_role`、`invalid_weight`（正有限数）、`duplicate_event_id`。
- **`offsets.json` 漂移**：兼容扁平与 `{"offsets":{...}}` 结构，使用 `FileInfo.size` 检测 `source_missing`、`offset_ahead_of_eof`、`pending_bytes`（warning）与非法负/非整数 offset。
- **L1/L2 同步一致性**：检测 `l1_missing`、`l1_behind_l2`、`l1_orphan_event`，空库无 `index.dat` 不误报；修复命令建议映射 `l1_behind_l2 → memlog sleep`、`l1_missing/l1_orphan_event → memlog sleep --deep`。
- **L1 分段完整性**：检测 manifest 引用但磁盘缺失的段文件 `segment_missing`（error，`memlog sleep --shallow` 可从 L2 全量重写自愈）、未被 manifest 引用的孤儿段 `orphan_segment`（warning，深层 Compaction 清理）、以及段文件存在但 manifest 缺失/损坏的 `segment_manifest_invalid`（warning，搜索正回退全量重建）。
- 存在 `error` 级 issue 时退出码 `1`，否则 `0`；全程不写 L2/L1/offsets。

### 检索可解释：`explain`

`memlog explain QUERY [--query TEXT] [--project-root DIR] [--file-filter PATH] [--event ID] [--limit 5] [--now TS] [--json]` 复用 `index_explain` 与 `src/explain.ae` 的 JSON/文本渲染：

- 返回 `query_tokens`、语料统计（`total_docs`/`candidate_docs`/`matched_docs`/`avgdl`）、Top-K 文档的逐项评分拆解（含 `coverage_factor`、`superseded`、`superseded_factor`）、每个命中词项的 `tf`/`df`/`idf`/`bm25_contrib` 与未命中词项。
- 指定 `--event ID` 时即使被项目/文件过滤、已撤回或零词项命中，也独立计算目标分数拆解并给出 `filter_reason`（`retracted` / `project_root_mismatch` / `file_filter_mismatch` / `zero_term_match` / `event_not_found`），用于快速定位“为什么搜不到”。
- `--now` 缺省为 `now_seconds()`；`search` 也支持可选 `--now TS`，便于在同一时间点核对两者分数完全一致。

### 评测归因与基线门禁

`src/eval.ae` 提供 `eval_run`（兼容旧入口）与无打印的 `eval_suite_run`，逐用例输出归因：`miss_recall`（期望 ID 未进 Top-10）、`low_rank`（期望 ID 仅位于第 6–10 位）、`forbidden_hit`（命中禁止 ID）、`stale_mismatch`（命中项 `stale` 真值不一致），并列出缺失/误召回 ID。CLI 支持 `--json`、`--out FILE`、`--only-failed`、`--save-baseline FILE`、`--baseline FILE`、`--threshold N`（默认 `0.01`）：

- 基线保存与 `--out` 均使用 `fs_atomic::write_atomic`；`--json` 仅输出单个合法 JSON 对象。
- 对比基线时检查 `recall_at_5`、`recall_at_10`、`mrr`、`ndcg_at_10`、`stale_accuracy` 与 `forbidden_cases`（回归方向为当前减基线，指标下降或 forbidden 命中数增加即为回归）；存在回归返回退出码 `2`，无回归返回 `0`。
- 未指定 `--baseline` 时保留原有硬阈值门禁（`--no-fail` 可跳过）。
## 6. OKF 导出

`export --format okf` 从 L0 与 L2 只读生成 Open Knowledge Format 风格目录：

```text
out/
  INDEX.md
  profiles/
    global.md
    projects/<profile>.md
  decisions/<event>.md
  sessions/<session>.md
```

- 全部文件使用 UTF-8 Markdown 与 YAML frontmatter。
- 决策文件包含事件 ID、会话、项目、时间、权重、涉及文件与原始正文。
- 会话文件保留高权重决策或事件数不少于 3 的会话原文。
- `INDEX.md` 与文档内链接形成双向可导航的交叉引用。
- 导出目标之外不写入任何文件，L2 保持字节不变。
- Git 友好增量导出：`INDEX.md` 不再写入易变墙钟时间戳；每个目标文件写入前与现有内容比较，内容相同则跳过写入并计入 `files_unchanged`，无变更时重跑导出零文件改写（JSON 输出 `files_written`/`files_unchanged`/`files_total`）。
- 隐私范围 `--scope all|team|personal`（默认 `all` 兼容旧行为）：`team` 仅导出 `session_id` 以 `team:` 开头的团队导入事件且不导出个人 L0 profiles；`personal` 仅导出非 `team:` 个人事件。

### OKF Sync 团队只读导入（`src/okfimport.ae`）

`memlog import --format okf --from DIR [--team NAME] [--project-root DIR] [--dry-run] [--json]`：

- **源目录严格只读**：仅 `list`/`walk_files`/`read_text`，不修改、删除或新增共享 OKF 目录任何文件。
- **L2 只追加**：解析 `decisions/*.md`（frontmatter 字段 + `## Content` 正文）与 `profiles/**/*.md`（去除 frontmatter 与自动生成的 `## Cross References`），新知识以 `session_id = "team:<team>"` 命名空间追加到本地 `l2/events.jsonl`（走 L2 排他锁），不覆盖个人 L0 profiles。
- **幂等增量导入**：导入事件 ID 由 `team|相对路径|原 event_id|正文内容` 双哈希确定性生成（`team_<fnv>_<h31>`）；再次导入相同内容时全部计入 `skipped`，不重复追加 L2；同文档内容更新会产生新 ID 追加新事件。
- `--dry-run` 只统计不写 L2；`--project-root` 可覆盖导入事件项目归属；`--json` 输出 `scanned/imported/skipped/profiles_imported/decisions_imported/team/dry_run`。
- 隐私隔离：个人 L2 事件与导入团队事件通过 `session_id` 前缀隔离；团队导出（`export --scope team`）不会泄露个人事件与个人 L0 profiles。

## 6.1 后台采集守护（`memlog watch`，P2.1）

`src/watch.ae` 提供低开销轮询守护进程，用于自动监听 Pi / Claude Code / Codex 会话目录：

```powershell
.\memlog.exe watch --source D:\sessions --format auto --interval-seconds 5 --min-events 1
.\memlog.exe watch --source D:\sessions --cycles 1 --json   # 定时任务/一次性模式
```

- 数据源：`--source DIR[,DIR...]` 支持单个/逗号分隔的目录或文件（目录递归扫描 4 层内 `.jsonl`）；未传时自动探测存在的 `%USERPROFILE%\.codex\sessions`、`.claude\projects`、`.pi\agent\sessions`。
- 低开销变更检测：每个源维护文件快照签名（路径 + size + mtime 排序拼接），签名未变则完全跳过 ingest；变化时调用增量 `ingest_source`，仅读 `l2/offsets.json` 之后的新字节。
- 阈值触发睡眠：累积新采集事件数达到 `--min-events`（默认 1，`0` 表示每轮尝试）后调用 `sleep --auto`，由自动睡眠自身门控决定浅层/深层或跳过；新会话 ≥ 3 且距上次深层睡眠 ≥ 24h 时可能直接进入深层睡眠。
- 运行控制：`--interval-seconds N`（默认 5，0 为无等待连续轮询）、`--cycles N`（0 为持续运行）、`--once`（等价 `--cycles 1`，适合 cron/schtasks）、`--format auto|pi|claude|codex|jsonl`、`--json`。
- 输出：文本模式每轮打印 `watch cycle ...` 与汇总行；`--json` 输出含 `cycles_executed`、`files_scanned`、`files_updated`、`events_ingested`、`sleep_runs`、`sleep_executed_runs`、`last_sleep_mode`、`errors` 与逐轮 `cycles` 数组的单个 JSON 对象。无效 `--format` 返回退出码 `2`；采集错误记入 `errors` 并输出到 stderr，不中断后续轮次。
- 定时任务集成：Windows 可用 `schtasks /create /sc minute /mo 5 /tn memlog-watch /tr "D:\path\memlog.exe watch --data-dir D:\data --source D:\sessions --once"`；Linux/macOS 可用 cron 定时调用 `memlog watch ... --once`。

## 6.2 性能压测基线（P1.2）

`scripts/bench_perf.ps1` 在 10k / 50k / 100k 事件规模下生成 L2 并测量 P95（默认 3 次冷启动、20 次 `record`、10 次增量浅层睡眠、20 次 `search`、10 次 `explain`、1 次深层 Compaction）：

```powershell
pwsh -NoProfile -File scripts\bench_perf.ps1 -OutFile scripts\bench_baseline.json
```

本机（AE 1.0.2，Windows）实测基线：

| 事件数 | 冷启动 shallow P95 | 增量 record P95 | 增量 shallow P95 | search P95 | explain P95 | deep Compaction | 合并后段数 |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 10,000 | 2276.7 ms | 15.3 ms | 1249.9 ms | 94.9 ms | 119.8 ms | 1952.3 ms | 3 |
| 50,000 | 5563.0 ms | 14.6 ms | 1480.6 ms | 554.3 ms | 652.5 ms | 6350.7 ms | 13 |
| 100,000 | 11120.6 ms | 21.0 ms | 2132.1 ms | 873.4 ms | 906.8 ms | 13449.3 ms | 25 |

增量浅层睡眠只解析 manifest 水位后的 L2 尾部并追加新段，但仍需重解析 `events_meta.tsv` 以重算全量 stale 标记，故随事件规模线性增长（10k 下 1.25s → 100k 下 2.13s），并非严格近常数；`record` 与 `search`/`explain` 保持低位（100k 下 record ~21ms、search ~873ms）。旧实现每次 `explain` 需全量重分词 L2，现与 `search` 共用段加载路径。基准受本机负载影响，以 `scripts/bench_baseline.json` 为准。

## 6.5 可选混合检索（Hybrid Search，默认关闭）

向量检索通道完全可选，默认 `--embed-backend none`（或 `MEMLOG_EMBED_BACKEND` 未设置），保持零外部依赖、纯离线行为，原有 `search` 与 `eval` 分数完全不变。

### Embedding 后端接口（`src/embed.ae`）

- `none`：关闭语义通道。
- `local-hash`：纯进程内确定性特征哈希向量（默认 384 维）：对分词 token（snake_case 权重更高）与 ASCII 3-char shingles 做双哈希（`fnv1a32`/`hash_str_31`）符号投影，L2 归一化；无需网络、模型文件或第三方库。
- `openai`（别名 `openai-compatible`）：OpenAI 兼容 `/v1/embeddings` 接口（`--embed-endpoint` / `MEMLOG_EMBED_ENDPOINT`、`--embed-model` / `MEMLOG_EMBED_MODEL`、API Key 读取 `MEMLOG_EMBED_API_KEY` 或 `OPENAI_API_KEY`，不落盘密钥）。为避免 AE 1.0.2 `tcp_connect`/`tcp_dial` 连接失败直接 trap 退出进程，外部请求通过系统 `curl` 子进程发送（JSON body 先写入 `l1/embed_req_*.json` 临时文件并以 `--data-binary @file` 传入，绕开 `run_command` 参数双引号限制，请求后删除临时文件）；连接拒绝、超时、HTTP 非 200 或模型维度不匹配均返回结构化错误，自动回退到 BM25（`vector_active=false`、`hybrid_note` 说明原因），绝不使进程异常退出。

### 向量持久化（`src/vectors.ae`）

- 可重建向量文件：`<data_dir>/l1/vectors.dat` 与 `<data_dir>/l1/vectors_meta.json`（记录 `model_tag = kind:model` 与 `dim`），属 L1 派生数据，删除后可通过 `sleep` 从 L2 全量重建，绝不写入 L2。
- 浅层睡眠增量：仅对尚未出现在 `vectors.dat` 的非撤回标记事件生成向量，以追加方式写入；向量以定宽 4 hex 字符的量化 int16 编码（往返零浮点字符串解析开销）。
- 深层睡眠合并：从当前 L2 全量去重重算并原子重写 `vectors.dat`，清理过期/无效向量记录（被 `retract` 的事件本身向量允许保留在文件中，但检索阶段会被严格过滤，且撤回标记本身从不向量化）。
- 模型标签不一致时自动触发全量重建，避免跨模型向量混用。

### 混合融合与可解释性（`src/hybrid.ae`）

- 向量相似度：查询向量与已存向量计算 cosine，候选文档先经与 BM25 相同的 `index_doc_visible` 过滤（排除 `retracted`、满足 `project_root`/`file_filter`），再叠加 `stale_factor`/`superseded_factor` 惩罚。
- 融合：BM25 Top-N 与向量 Top-N 使用既有 `index_rrf_fuse`（`k=60`）融合，融合后的 `SearchHit.score` 即 `rrf_score`。
- `explain` 透明字段：顶层新增 `hybrid_enabled`、`vector_active`、`embed_backend`、`hybrid_note`；每条 `docs` 与 `target` 均含 `bm25_rank`、`vector_rank`、`vector_score`、`rrf_score`（向量未命中或未进候选窗口时 `vector_rank=0`；`bm25_rank=0` 表示在 BM25 候选窗口之外或被过滤）。混合模式下 `docs` 按 `rrf_score` 排序，但每条 `final_score` 仍严格等于 `explain_score_doc` 的纯 BM25 内核分数，保证两套分数同时可核对。

## 7. MCP 契约

`src/mcp.ae` 通过 stdin/stdout 提供 JSON-RPC 2.0 服务，stdout 仅输出协议响应，诊断信息写入 stderr。

工具清单：

1. `memory_profile_get`
2. `memory_profile_update`
3. `memory_search`
4. `memory_read_context`
5. `memory_record`（支持可选 `supersedes` 取代旧决策）
6. `memory_context`（按字节预算一次性装配 L0 画像与高分 L1/L2 记忆片段）
7. `memory_retract`（追加撤回标记，使指定事件退出召回）
8. `memory_status`

`memory_search` 在原有命中字段之外增加 `age_days` 与 `stale_hint`。`memory_status` 返回结构化的 L0/L1/L2 与睡眠健康信息。`memory_record` 只追加 L2，并规范化 `project_root`。

## 8. 模块结构

```text
src/
  main.ae       # CLI 分发与参数解析
  types.ae      # Event、SearchHit、EvalMetrics 等核心类型
  paths.ae      # 可执行文件与数据目录绝对路径解析
  tokenizer.ae  # 中英日朝/代码混合分词
  store.ae      # L2 JSONL 只追加读写、上下文窗口与偏移量
  ingest.ae     # Pi/Claude/Codex/通用 JSONL 增量采集
  index.ae      # 倒排索引（整数键 postings + 候选预筛）、BM25、时间衰减、stale 降权与 RRF 融合
  l1shards.ae   # L1 时间/追加顺序分段存储、增量追加与深层 Compaction
  l1meta.ae     # L1 轻量事件元数据 TSV、会话缓存与 stale_ids.txt
  watch.ae      # 会话目录监听守护（快照签名变更检测 + 增量 ingest + 阈值 sleep --auto）
  okfimport.ae  # OKF 团队知识只读导入（幂等、L2 只追加、团队命名空间隔离）
  embed.ae      # 可插拔 Embedding 后端（none / local-hash / OpenAI 兼容接口）
  vectors.ae    # 可重建 L1 向量存储 l1/vectors.dat 增量与合并
  hybrid.ae     # BM25 + 向量 RRF 混合检索与通道排名归因
  profile.ae    # L0 Markdown 画像读写与分文件管理
  sleep.ae      # 浅层/深层/自动睡眠、L0 体检、锁与状态
  status.ae     # status/doctor 汇总与文本/JSON 输出
  doctor.ae     # doctor --deep 只读深度完整性诊断
  setup.ae      # 各 Agent MCP 配置片段生成
  export.ae     # OKF Markdown 导出
  explain.ae    # explain 索引加载与 JSON/文本渲染
  eval.ae       # 离线基准、归因与基线回归门禁
  mcp.ae        # MCP JSON-RPC 2.0 服务
```

## 9. 构建与验证

编译器：`D:\DevTools\ae-target\release\ae.exe`

```powershell
& 'D:\DevTools\ae-target\release\ae.exe' build src\main.ae -o memlog.exe
.\memlog.exe eval
pwsh -NoProfile -File tests\e2e_test.ps1 -SkipBuild
```

端到端测试不使用 Mock，真实调用 `memlog.exe`（24 组场景、568 条断言），覆盖 `init`、`record`（含 `--supersedes` 与 A→B→C 链、非法 `--role` 拒绝）、`retract --event`、`explain --event`（`superseded=true`、`filter_reason="retracted"`）、诊断只读哈希校验、真实 `git worktree` 跨路径归一化、可选混合检索（local-hash + 真实回环 HTTP OpenAI 兼容后端与失败回退）、L1 分段增量追加/Compaction/只读检索与回退/段丢失自愈、并发 record 与并发 ingest 串行化、日文/韩文检索、索引内容上限、`sleep --deep --apply` L0 待审 diff、`memlog watch` 守护与实时追加采集、OKF 增量导出/只读团队导入/隐私范围隔离、三类日志采集与增量续传、`search`、`read`、`profile`、三类睡眠、`status`、`doctor`、`doctor --deep`、`setup`、OKF 导出、MCP stdin/stdout JSON-RPC 与 `eval` 归因/基线门禁；测试路径统一使用正斜杠与 `$IsWindows` 分支，可在 Windows / Linux / macOS 的 pwsh 7 下运行；构建前先删除旧 `memlog.exe`，确保重复运行稳定通过。

离线金标 `eval/golden.jsonl` 共 53 条用例（事件库 `eval/sessions/sample_cn_code.jsonl` 72 条事件），在原有中文模糊查询、代码标识符、跨会话决策、文件过时、多项目隔离之外新增：长上下文工具输出噪声（5 条）、A→B→C 多轮决策链（7 条）、跨 worktree/路径归一化（8 条）、中英混排代码符号（10 条）、日文/韩文检索（3 条）。当前基线指标：`recall@5=1.0`、`recall@10=1.0`、`mrr=1.0`、`ndcg@10=0.9919`、`stale_acc=1.0`、`forbidden_cases=0`。

## 9.1 跨平台 CI 与发布（P2.3）

仓库内置 `.github/workflows/ci.yml`：

- 触发：`push`（`main` 与 `v*` tag）、`pull_request`、`workflow_dispatch`。
- 矩阵：`windows-latest`、`ubuntu-latest`、`macos-latest`（`fail-fast: false`）。
- 构建：检出 memlog 到 `memlog/`，检出 `bdprk/ae` 的 AE 1.0.2 提交 `256618f` 到 `ae/ae/`（使 `use "../../ae/ae/std/..."` 相对路径成立；私有仓库可配 `secrets.AE_REPO_TOKEN`，默认回退 `github.token`），`cargo build --release --manifest-path ae/ae/Cargo.toml` 构建 AE 编译器，再编译 `src/main.ae -o memlog.exe`（非 Windows 平台 `chmod +x`）。
- 回归门禁：仓库提交 `eval/baseline.json`（当前基线：`recall@5=1.000000`、`recall@10=1.0`、`mrr=1.0`、`ndcg@10=0.991454`、`stale_acc=1.0`、`forbidden_cases=0`），CI 运行 `memlog.exe eval --json --baseline eval/baseline.json --threshold 0.01`，任何指标回退退出码 `2` 即阻断流水线。
- 全量验证：`tests/e2e_test.ps1 -SkipBuild -AeCompiler <ae>`（24 组、568 条断言）。
- 产物打包：Windows 生成 `memlog-windows-x64.zip`（含 `memlog.exe`、README/DESIGN、`eval/`）；Linux 生成 `memlog-linux-x64.tar.gz`；macOS 生成 `memlog-macos-<arch>.tar.gz`（含可执行 `memlog` 与文档/金标）；通过 `actions/upload-artifact@v4` 上传。
- 发布：推送 `v*` tag 时 `release` job 下载全平台产物并调用 `gh release create "$GITHUB_REF_NAME" dist/* --generate-notes` 自动创建 GitHub Release。

## 10. AE 1.0.2 实现约束

- 采用强类型数据结构、显式 `Result`/`match` 与线性控制流。
- 仅引用 `D:/用户/trevv/桌面/ae/ae/std/...` 下的 AE 标准库与仓库内模块。
- 跨结构体传递向量字段时逐项复制，规避 AE 1.0.2 编译器对结构体字段直接移动的限制。
- **禁止裸 move 借用值**：不得将借用结构体字段或 `Vec[string]` 元素直接传给按值 `string` 参数（AE 生成的 C 会在被调函数内 `ae_str_release` 释放调用方仍持有的字符串，造成 `0xC0000374` 堆损坏）；辅助函数统一使用 `&string` 参数，结构体字面量来自 `vec[i].field` 时显式 `slice(..., 0, len(...))` 深拷贝。
- 字符串 `+` 拼接与 `join` 会消费参数所有权，复用字符串必须显式复制；不支持括号内的 `if/else` 值表达式与 `&local_string` 显式取址，需使用普通 `if` 赋值与自动借用。
- 字节截断必须使用 UTF-8 边界安全函数，避免切碎中文与多字节字符。

### 平台构建

macOS CI 在临时检出的 AE 源码根目录执行 `git apply ../../memlog/scripts/macos/runtime.patch`，启用 _DARWIN_C_SOURCE 以提供文件锁和信号声明，并用 poll 和 getaddrinfo 适配单套接字等待及 IPv4 解析，再编译 AE。macOS 在 AE 编译 memlog 时将 scripts/macos 加入 CPATH。SDK 缺少 C11 threads.h 时，兼容头用系统 pthread 实现 AE 1.0.2 生成代码引用的线程接口。产物仍为单二进制。CI 通过独立 pwsh 进程运行 E2E，使用该进程退出码判定结果。OKF 的 decisions 和 sessions 均写入实际子目录。

### 发布包自检

CI 将基线与金标一起放在发布包的 eval/ 目录。上传前在独立临时目录解包并运行包内二进制的 eval --json --baseline eval/baseline.json，确认可执行权限、样本和基线可用。

### 外部向量接口验证

E2E 在本地回环地址运行兼容 OpenAI 接口的字符二元组向量服务。服务对每段输入独立计算 256 维归一化频率向量。测试通过真实 sleep 和 explain 检查不同查询的向量首位结果，并覆盖服务不可用时的 BM25 回退。该用例验证接口与排序，不衡量神经模型的语义质量。

### 并发写入与事件 ID

CLI 与 MCP 新建的手工记录及撤回事件，在持有 events.jsonl.lock 时将追加前的 L2 字节位置加入 ID，避免同一数据目录下多个进程在同一毫秒生成重复 ID。已有 ID 和导入来源标识保持原样。调用方应直接保存返回的完整 ID。E2E 同时启动 12 个写进程，逐条核对中文正文、位置、返回 ID 和既有前缀，并对诊断前后的数据目录做全文件哈希比对。

### 查询时间

使用 search --now 指定 Unix 秒时，排名衰减和 JSON 字段 age_days 使用同一时间。事件时间晚于查询时间时，天数取零。

### 分片读取边界

分片有效时，search、explain 和浅睡眠通过字节偏移仅读取 L2 未索引的尾部。检索按段扫描，仅为查询词建立倒排表，保留全库文档总数、总词数与查询词的全库文档频率。仅保留符合过滤条件的命中文档、指定解释目标与混合检索所需的向量候选。explain 另保留未命中候选的 ID，以便处理后续撤回。全库高频查询或无过滤的向量检索仍可能保留大量候选。若中途遇到损坏分片，检索会丢弃已加载的部分结果再回退。睡眠只将本轮读取范围写入清单，后续追加由下轮处理。全量读取期间若 L2 大小发生变化，本次重建跳过，可重试 sleep。

在同一份 10 万事件、5 项目的深睡眠索引上，指定项目 proj1 查询“topic1 中文分词”。Windows 单次进程峰值工作集对照（旧版 012ffdb → 查询词索引）为 search 344.4 → 40.1 MiB，explain 344.2 → 50.4 MiB。此处为特定查询的实测值，不代表所有查询的内存上限。

### Eval 绝对门禁

CI 在基线比较后运行全量 E2E，直接检查真实 CLI 的 JSON 指标。即使更新基线或调整比较容差，仍须满足 recall@5 ≥ 0.96、recall@10 = 1、MRR ≥ 0.97、nDCG@10 ≥ 0.95、stale_accuracy = 1、forbidden_cases = 0。

多词查询的基础覆盖因子为 1 + 命中词 IDF 之和 / 所有查询词 IDF 之和。若只命中部分词，且首个查询词与正文开头的完整 ASCII 标识符相同（忽略大小写），则取基础因子与 2 的平均值。单词查询和完整覆盖保持原分数。可用 explain 查看最终 coverage_factor。
