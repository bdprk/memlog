# One-off: remove dead code clusters identified in the 2026-12-27 review.
# Each op: (file, start_anchor_line, end_anchor_line_or_None_for_EOF, replacement_text)
# start/end anchors must match a full line exactly and uniquely; end is exclusive.
import sys, io

ROOT = r"D:\用户\trevv\桌面\memlog\src"

SEP = "// ---------------------------------------------------------------------------"

OPS = [
    # --- mcp.ae: dead structs ---
    ("mcp.ae", "pub struct MemSleepReport {", "pub struct MemIdGen {", ""),
    ("mcp.ae", "struct MemTokenBag {", "pub fn memlog_idgen_new() -> MemIdGen {",
     SEP + "\n// Small shared helpers\n" + SEP + "\n\n"),
    # --- mcp.ae: dead helpers ---
    ("mcp.ae", "fn mem_string_in_list(items: &Vec[string], value: &string) -> bool {",
     "fn mem_normalize_project_root(project_root: &string) -> string {", ""),
    ("mcp.ae", "fn mem_normalize_project_root(project_root: &string) -> string {",
     "pub fn memlog_owned(text: &string) -> string {", ""),
    ("mcp.ae", "pub fn memlog_normalize_project_root(project_root: &string) -> string {",
     "pub fn memlog_global_dir(data_dir: &string) -> string {",
     SEP + "\n// Paths, offsets and L0 profile files\n" + SEP + "\n\n"),
    # --- mcp.ae: dead second tokenizer/index engine ---
    ("mcp.ae", "fn mem_is_ascii_upper(b: i64) -> bool {",
     "fn mem_snippet(content: &string, max_len: i64) -> string {", ""),
    ("mcp.ae", "fn mem_copy_strings(items: &Vec[string]) -> Vec[string] {",
     "fn mem_load_stale_flags(data_dir: &string) -> Map[string, i64] {", ""),
    # --- mcp.ae: dead char-offset ingest cluster ---
    ("mcp.ae", "fn mem_offsets_load(data_dir: &string) -> Map[string, i64] {",
     "fn mem_file_changed(project_root: &string, raw_file: &string, event_ts: i64) -> bool {", ""),
    # --- mcp.ae: dead MCP-side sleep wrappers ---
    ("mcp.ae", "fn mem_file_changed(project_root: &string, raw_file: &string, event_ts: i64) -> bool {",
     "fn mem_doc_string_array(doc: &JsonDoc, node: i64, key: &string) -> Vec[string] {", ""),
    # --- mcp.ae: dead second eval implementation ---
    ("mcp.ae", "fn mem_eval_case_from_doc(doc: &JsonDoc) -> MemEvalCase {",
     "fn mem_tool_descriptor(",
     SEP + "\n// MCP tool descriptors\n" + SEP + "\n\n"),
    # --- sleep.ae: dead deep_sleep aliases ---
    ("sleep.ae", "pub fn deep_sleep(markdown: &string, project_root: &string) -> DeepSleepReport {",
     "fn sleep_merge_duplicate(target: &mut DeepSleepReport, item: &DuplicateRule) -> () {", ""),
    # --- sleep.ae: dead dream-cursor cluster (cursor arithmetic bug + unbounded snapshot) ---
    ("sleep.ae", "fn deep_cursor_path(data_dir: &string) -> string {",
     "fn lifecycle_positive_env(name: &string, fallback: i64) -> i64 {",
     SEP + "\n// L0 budget / anti-bloat health, sleep mutex, state file, and gated auto sleep\n" + SEP + "\n\n"),
    # --- profile.ae: dead aliases ---
    ("profile.ae", "pub fn project_key(project_root: &string) -> string {",
     "pub fn profile_l0_dir(data_dir: &string) -> string {", ""),
    ("profile.ae", "pub fn global_profile_path(data_dir: &string) -> string {",
     "pub fn profile_project_path(data_dir: &string, project_root: &string) -> string {", ""),
    ("profile.ae", "pub struct ProfilePaths {",
     "fn profile_strip_quotes(text: &string) -> string {", ""),
    ("profile.ae", "pub fn profile_paths(data_dir: &string, project_root: &string) -> ProfilePaths {",
     "pub fn profile_read(path: &string) -> ReadResult {", ""),
    # --- embed.ae: dead helper ---
    ("embed.ae", "fn emb_sign_hash(h1: i64, h2: i64) -> f64 {",
     "fn emb_sqrt(x: f64) -> f64 {", ""),
]

# profile.ae P4: layered topic/MEMORY.md layer runs to EOF.
P4_FILE = "profile.ae"
P4_ANCHOR = "// Layered L0 (Claude Code style): MEMORY.md index + four topic files."

def load(path):
    with io.open(path, "r", encoding="utf-8", newline="") as f:
        text = f.read()
    crlf = "\r\n" in text
    lines = text.split("\n")
    return lines, crlf

def save(path, lines, crlf):
    out = lines
    if crlf:
        out = [ln + "\r" if not ln.endswith("\r") else ln for ln in lines]
    with io.open(path, "w", encoding="utf-8", newline="") as f:
        f.write("\n".join(out))

def find_unique(lines, anchor):
    idxs = [i for i, ln in enumerate(lines) if ln == anchor or ln == anchor + "\r"]
    if len(idxs) != 1:
        raise SystemExit("anchor %r: found %d matches (need exactly 1)" % (anchor, len(idxs)))
    return idxs[0]

def main():
    import os
    os.chdir(ROOT)
    cache = {}
    def get(name):
        if name not in cache:
            cache[name] = load(name)
        return cache[name]

    for name, start, end, repl in OPS:
        lines, crlf = get(name)
        si = find_unique(lines, start)
        ei = find_unique(lines, end)
        if ei <= si:
            raise SystemExit("anchor order broken for %r in %s (start=%d end=%d)" % (start, name, si, ei))
        repl_lines = repl.split("\n") if repl else []
        lines[si:ei] = repl_lines
        cache[name] = (lines, crlf)
        print("OK  %-10s removed %4d lines  [%s ...]" % (name, ei - si, start[:60]))

    # P4: topic layer to EOF (include preceding separator line if present)
    lines, crlf = get(P4_FILE)
    si = find_unique(lines, P4_ANCHOR)
    if si > 0 and lines[si - 1].rstrip("\r").startswith("// ---"):
        si -= 1
    removed = len(lines) - si
    lines = lines[:si]
    # trim trailing blank lines to at most one
    while len(lines) >= 2 and lines[-1].rstrip("\r") == "" and lines[-2].rstrip("\r") == "":
        lines.pop()
    cache[P4_FILE] = (lines, crlf)
    print("OK  %-10s removed %4d lines  [Layered L0 topic layer -> EOF]" % (P4_FILE, removed))

    for name, (lines, crlf) in cache.items():
        save(name, lines, crlf)
    print("ALL DONE")

if __name__ == "__main__":
    main()