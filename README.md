# memlog

本地优先、Agent 无关的长期记忆引擎，使用 AE 1.0.2 原生语法与标准库实现，编译为单个 `memlog.exe`。

## 核心能力

- **L0 可编辑画像**：`l0/global.md` 与项目级 Markdown 画像，人工可读可改；内置 200 行预算、重复规则与失效文件引用检查。
- **L1 可重建索引**：中英日朝与代码混合分词（含大写缩写驼峰切分、下划线 `snake_case` 完整标识符保留与 2.5x 精确标识符权重；单事件参与索引的内容上限 256KiB，L2 原文不受影响）、idf 加权查询覆盖率因子、缓和权重先验、BM25、时间衰减、Git `stale` 与决策 `supersedes` 降权；整数键倒排 + 候选预筛；分段存储（`l1/segments/`），浅层睡眠仅追加增量段，深层睡眠 Compaction 合并旧段；不保存有损摘要，可从 L2 全量重建。
- **L2 权威原始日志**：`l2/events.jsonl` 严格只追加，保留原始上下文；`read` 可按字节预算回溯前后 N 轮原文。
- **多 Agent 增量采集**：支持 Pi、Claude Code、Codex JSONL，默认自动识别格式；支持单文件或递归目录，并通过 `l2/offsets.json` 续传。
- **三态生命周期**：活跃期只追加；浅层睡眠增量更新 L1 与 `stale`；深层睡眠执行 L0 体检与 L1 压缩重建；`sleep --auto` 按事件、时间和会话阈值门控。
- **产品化诊断与接入**：提供 `status`、`doctor`、`doctor --deep`、`explain`、`setup`、OKF 导出与 MCP stdio 服务。
- **Eval 驱动与回归门禁**：内置评测输出逐用例归因、支持基线保存/对比与 `--threshold`，回归时返回退出码 `2` 供 CI 直接门禁。

## 构建

```powershell
& 'D:\DevTools\ae-target\release\ae.exe' build src\main.ae -o memlog.exe
```

## 快速开始

```powershell
.\memlog.exe init --data-dir .\data
.\memlog.exe record --data-dir .\data --project-root D:\repo\demo --content "采用本地优先架构"
.\memlog.exe record --data-dir .\data --project-root D:\repo\demo --content "数据库迁移为 PostgreSQL" --supersedes evt_old_id
.\memlog.exe retract --data-dir .\data --event evt_wrong_id --reason "错误记录已撤回"
.\memlog.exe ingest --data-dir .\data --source "$env:USERPROFILE\.codex\sessions" --format auto
.\memlog.exe search --data-dir .\data "本地优先" --json
.\memlog.exe read --data-dir .\data --event evt_old_id --session cli --before 3 --after 3
.\memlog.exe profile update --data-dir .\data --project-root D:\repo\demo --content "# 项目约束`n- 迁移必须可回滚"
.\memlog.exe explain --data-dir .\data "本地优先" --json
.\memlog.exe sleep --data-dir .\data --auto --json
.\memlog.exe status --data-dir .\data
.\memlog.exe doctor --data-dir .\data --json
.\memlog.exe doctor --data-dir .\data --deep --json
.\memlog.exe export --data-dir .\data --format okf --out .\knowledge
.\memlog.exe mcp-serve --data-dir .\data
```

未传 `--data-dir` 时，优先使用环境变量 `MEMLOG_DATA_DIR`，否则使用当前目录下的 `.memlog`。

## 日志采集

`ingest` 支持以下格式：

- `pi`：Pi JSONL 会话日志。
- `claude`：Claude Code `user`、`assistant`、`tool_use`、`tool_result` 消息及文件路径。
- `codex`：Codex `session_meta`、`response_item`、`event_msg`、消息与工具调用。
- `jsonl`：通用 JSONL 规范化适配器。
- `auto`：默认值，逐行按结构自动识别。

`--source` 可传单个文件或目录；目录会递归扫描 `.jsonl`，并根据 `l2/offsets.json` 只读取新增内容。`project_root` 会统一路径分隔符、去除尾斜杠，并在可用时从 Git worktree 解析到主仓库根目录。

## 后台采集守护（watch）

```powershell
# 持续监听 Pi / Claude Code / Codex 会话目录，增量 ingest 后按阈值触发 sleep --auto
.\memlog.exe watch --data-dir .\data --source D:\sessions --format auto --interval-seconds 5 --min-events 1

# 单次扫描模式，适合 cron / Windows 任务计划程序定时调用
.\memlog.exe watch --data-dir .\data --source D:\sessions --cycles 1 --json
```

- 未传 `--source` 时自动探测存在的 `%USERPROFILE%\.codex\sessions`、`.claude\projects`、`.pi\agent\sessions`。
- 每轮以文件路径 + size + mtime 快照签名判断变化，未变源不重复 ingest；变化源通过 `l2/offsets.json` 只读新增字节。
- 累计新事件达到 `--min-events`（默认 1）时调用 `sleep --auto`，由自动睡眠门控决定浅层/深层/跳过。
- `--cycles N`（0 为持续）、`--once`、`--interval-seconds N`、`--json` 输出逐轮与汇总统计。

定时任务示例：

```powershell
schtasks /create /sc minute /mo 5 /tn memlog-watch /tr "D:\path\to\memlog.exe watch --data-dir D:\data --source D:\sessions --cycles 1"
# crontab -e: */5 * * * * /path/to/memlog watch --data-dir /data --source ~/.codex/sessions --cycles 1
```

## 睡眠与健康检查

```powershell
.\memlog.exe sleep --shallow
.\memlog.exe sleep --deep
.\memlog.exe sleep --auto
.\memlog.exe sleep --auto --force
.\memlog.exe sleep --deep --apply
```

- 浅层睡眠：零 LLM，增量索引新增 L2 事件并检测 Git `stale`。
- 深层睡眠：执行 L0 行数/重复/失效引用体检，并压缩重建 L1（含分段 Compaction）；不会改写 L2。
- L0 维护建议（`--apply`）：`sleep --deep --apply` 仅输出可审阅统一 diff（清理重复规则与纯失效路径规则行，含正文的失效引用列入 `[l0-review]`），不静默修改 L0 文件。
- 自动睡眠：有新增事件时执行浅层睡眠；距上次深层睡眠超过 24 小时且新增会话数至少为 3 时执行深层睡眠；`--force` 可强制深层睡眠。
- 互斥锁：`l1/sleep.lock` 保存时间戳与 token，配合进程内核文件锁；默认 600 秒超时后可自动恢复陈旧锁。
- 睡眠状态：`l1/sleep_state.json` 保存 `last_shallow_ts`、`last_deep_ts`、`last_event_count`、`last_session_count`。

`status` 与 `doctor` 会报告 L0/L1/L2 路径与存在性、事件/会话/项目数量、索引新鲜度、`stale` 占比、L0 预算与引用问题、睡眠状态、锁状态及建议；两者均支持 `--json`、`--project-root` 与 `--max-lines`。

## 可选混合检索（Hybrid Search）

默认关闭语义检索（`--embed-backend none`），零外部依赖。开启后由 `sleep` 生成向量写入可重建的 `l1/vectors.dat`，检索时用 RRF 融合 BM25 与向量余弦排名：

```powershell
# 本地确定性特征哈希向量（无需网络、无需模型文件）
.\memlog.exe sleep --data-dir .\data --shallow --embed-backend local-hash
.\memlog.exe search --data-dir .\data "事件驱动 同步" --embed-backend local-hash --json
.\memlog.exe explain --data-dir .\data "事件驱动 同步" --embed-backend local-hash --json

# OpenAI 兼容外部接口（通过系统 curl 发送，失败自动回退 BM25 不崩溃）
.\memlog.exe sleep --data-dir .\data --shallow --embed-backend openai `
  --embed-endpoint https://api.openai.com/v1/embeddings --embed-model text-embedding-3-small
# 密钥通过环境变量 MEMLOG_EMBED_API_KEY 或 OPENAI_API_KEY 提供，不写入任何状态文件
```

- 浅层睡眠只增量生成新事件向量并追加到 `vectors.dat`；深层睡眠全量去重合并重写 `vectors.dat`；模型标签变化自动重建。
- 向量候选与 BM25 一样过滤 `retracted` 与 `project_root`/`file_filter`，并施加 `stale`/`superseded` 降权。
- 混合 `explain` 顶层输出 `hybrid_enabled`、`vector_active`、`embed_backend`、`hybrid_note`，每条结果输出 `bm25_rank`、`vector_rank`、`vector_score`、`rrf_score`（同时保留纯 BM25 评分核的 `final_score` 供对照）；外部向量服务不可达时自动回退 BM25。

## 检索可解释诊断

`explain` 与 `search` 共用 `src/index.ae` 的单一评分核，保证同一 `now_ts` 下 `final_score` 完全一致：

```powershell
.\memlog.exe explain --data-dir .\data "本地优先 架构" --json
.\memlog.exe explain --data-dir .\data "本地优先" --event evt_123 --project-root D:\repo\demo --json
.\memlog.exe explain --data-dir .\data "本地优先" --file-filter src/main.ae --limit 5 --now 1734940000
```

输出包含查询分词 `query_tokens`、语料统计（`total_docs`/`candidate_docs`/`matched_docs`/`avgdl`）、Top-K 每条文档的逐项拆解（`bm25_raw`、`raw_weight`、`role_factor`、`tool_len_factor`、`effective_weight`、`coverage_factor`、`stale`、`stale_factor`、`superseded`、`superseded_factor`、`age_days`、`decay_factor`、`final_score`）、每个命中词项的 `tf`/`df`/`idf`/`bm25_contrib` 与未命中词项；每条文档同时提供展平字段与 `score` 子对象，便于直接读取。指定 `--event ID` 时即使被过滤、已撤回或零词项命中也会给出明确 `filter_reason`（`retracted` / `project_root_mismatch` / `file_filter_mismatch` / `zero_term_match` / `event_not_found`）、完整目标分数拆解与 `unmatched_terms`，做到“为什么搜不到”一眼定位。

`doctor --deep` 在常规状态报告之上追加只读深度体检：按原始文本逐行记录 L2 `events.jsonl` 的 1-based 行号与字节偏移量，检测非法 JSON、缺失必填字段、非法 `role`/`weight`、重复 `event_id`；检测 `offsets.json` 的 `source_missing`、`offset_ahead_of_eof`、`pending_bytes`；校验 L1/L2 同步（`l1_missing`、`l1_behind_l2`、`l1_orphan_event`）并给出 `memlog sleep` / `memlog sleep --deep` 修复命令。任何 `error` 级问题返回退出码 `1`，健康库返回 `0`；绝不修改 L2。

## Agent 接入

`setup` 会输出当前 `memlog.exe` 绝对路径和 `--data-dir` 对应的可粘贴配置：

```powershell
.\memlog.exe setup claude-code --data-dir .\data
.\memlog.exe setup codex --data-dir .\data --json
.\memlog.exe setup all --data-dir .\data
```

支持目标：`claude-code`、`codex`、`cursor`、`antigravity`、`gemini-cli`、`pi`、`all`。

## OKF 导出与团队只读同步（OKF Sync）

```powershell
# Git 友好增量导出（内容未变的文件不重写，INDEX.md 无易变时间戳）
.\memlog.exe export --data-dir .\data --format okf --out .\knowledge --json

# 只导出可分享的团队知识（不含个人 L2 事件与个人 L0 profiles）
.\memlog.exe export --data-dir .\data --format okf --out .\team_knowledge --scope team

# 只读导入团队 OKF 目录（源目录不变，L2 只追加，重复导入幂等）
.\memlog.exe import --data-dir .\data --format okf --from .\team_knowledge --team atlas-team --json
.\memlog.exe import --data-dir .\data --format okf --from .\team_knowledge --team atlas-team --dry-run --json
```

- 导出目录包含 UTF-8 Markdown、YAML frontmatter 与交叉引用 `INDEX.md`，组织为 `profiles/`、`decisions/` 和 `sessions/`；导出只读取 L0/L2，不会修改 `l2/events.jsonl`。
- 增量导出：写入前对比现有文件内容，相同则跳过；JSON 输出 `files_written`/`files_unchanged`/`files_total`，`--scope all|team|personal` 控制隐私范围（`team` 仅导出 `team:` 会话事件且不含个人 L0 profiles）。
- 只读导入：导入事件进入 `team:<name>` 会话命名空间并追加到本地 L2，不覆盖个人 L0；确定性事件 ID 保证重复导入幂等，`--dry-run` 仅预览不落盘。

## MCP 服务

`mcp-serve` 通过 stdin/stdout 提供 JSON-RPC 2.0 服务，工具包括：

1. `memory_profile_get`
2. `memory_profile_update`
3. `memory_search`（结果包含 `age_days` 与 `stale_hint`）
4. `memory_read_context`
5. `memory_record`（支持可选 `supersedes` 取代旧决策）
6. `memory_context`（按字节预算一次性装配 L0 画像与高分 L1/L2 记忆片段）
7. `memory_retract`（追加撤回标记，使错误或敏感记忆彻底退出召回）
8. `memory_status`

## 性能压测

```powershell
pwsh -NoProfile -File scripts\bench_perf.ps1 -OutFile scripts\bench_baseline.json
```

默认测 10k / 50k / 100k 事件规模的冷启动 `sleep --shallow`、增量 `record`、增量 `sleep --shallow`、`search`、`explain` 与深层 Compaction 的 P95 延迟。本机实测基线（详见 `DESIGN.md` 6.2 节与 `scripts/bench_baseline.json`）：

| 事件数 | 冷启动 shallow P95 | 增量 record P95 | 增量 shallow P95 | search P95 | explain P95 | deep Compaction |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 10,000 | 2276.7 ms | 15.3 ms | 1249.9 ms | 94.9 ms | 119.8 ms | 1952.3 ms |
| 50,000 | 5563.0 ms | 14.6 ms | 1480.6 ms | 554.3 ms | 652.5 ms | 6350.7 ms |
| 100,000 | 11120.6 ms | 21.0 ms | 2132.1 ms | 873.4 ms | 906.8 ms | 13449.3 ms |

## 验证

```powershell
.\memlog.exe eval --json --save-baseline .\eval_baseline.json
.\memlog.exe eval --json --baseline .\eval_baseline.json --threshold 0.01
pwsh -NoProfile -File tests\e2e_test.ps1
```

`eval` 对每条 golden 用例输出归因分类（`miss_recall` / `low_rank` / `forbidden_hit` / `stale_mismatch`）与 `missing_ids`、`forbidden_hit_ids`、`stale_mismatch_ids`、`low_rank_ids`、`unexpected_hit_ids`、`hit_ids`。常用参数：

- `--json`：仅输出单个合法 JSON 对象（`--out FILE` 可用 `write_atomic` 落盘）。
- `--only-failed`：仅过滤展示/JSON 中的 `cases`，汇总指标仍基于全部用例。
- `--save-baseline FILE`：保存五项浮点指标与 `forbidden_cases`。
- `--baseline FILE --threshold N`：检测 `recall_at_5`、`recall_at_10`、`mrr`、`ndcg_at_10`、`stale_accuracy` 与 `forbidden_cases` 回归；存在回归返回退出码 `2`，无回归返回 `0`。
- `--no-fail`：未指定基线时跳过硬阈值失败；默认硬阈值仍要求 `recall@5 >= 0.96`、`recall@10 == 1.0`、`mrr >= 0.97`、`ndcg@10 >= 0.95`、`stale_acc == 1.0`。

端到端测试使用真实 `memlog.exe`（24 组场景、568 条断言），覆盖全部 CLI、`record --supersedes` 与非法 `--role` 拒绝、`retract --event`、`explain --event` 的 `superseded=true` 与 `filter_reason="retracted"` 归因、诊断只读性、真实 `git worktree` 跨目录归一化检索、可选混合检索、L1 分段/Compaction/段丢失自愈、并发 record/ingest 串行化、日文/韩文检索、索引内容上限、L0 `--apply` diff、`watch` 守护、OKF 增量导出/只读团队导入/隐私隔离、`eval` 归因与基线门禁、`doctor --deep` 真实坏行/越界 offset/段完整性、三路日志采集、OKF 导出与 MCP stdio 交互；路径已适配跨平台，可在 Windows / Linux / macOS 的 pwsh 7 下运行；构建前会先删除已存在的 `memlog.exe`，可稳定重复运行。

## CI 与发布

仓库内置 `.github/workflows/ci.yml`，在 `windows-latest`、`ubuntu-latest`、`macos-latest` 矩阵上执行：

1. 检出 memlog 与 `bdprk/ae`（AE 1.0.2 提交 `256618f`，检出至 `ae/ae/`）（私有仓库可通过 `AE_REPO_TOKEN` secret 提供访问），`cargo build --release` 构建 AE 编译器；
2. 编译 `src/main.ae -o memlog.exe`；
3. 运行 `memlog.exe eval --json --baseline eval/baseline.json --threshold 0.01` 回归门禁（回退退出码 `2` 阻断）；
4. 运行 `tests/e2e_test.ps1 -SkipBuild -AeCompiler <ae>` 全量端到端测试；
5. 打包并上传 `memlog-windows-x64.zip` / `memlog-linux-x64.tar.gz` / `memlog-macos-<arch>.tar.gz` 产物；推送 `v*` tag 时自动创建 GitHub Release 并附带全平台产物。

本地等价门禁：

```powershell
.\memlog.exe eval --json --baseline eval\baseline.json --threshold 0.01
```

内置金标 `eval/golden.jsonl` 包含 53 条用例（覆盖中文模糊查询、代码标识符、跨会话决策、文件过时、多项目隔离、长上下文工具噪声、A→B→C 决策链、跨 worktree 路径归一化、中英混排代码符号与日文/韩文检索），当前基线：`recall@5=1.0`、`recall@10=1.0`、`mrr=1.0`、`ndcg@10=0.9919`、`stale_acc=1.0`、`forbidden_cases=0`。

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
