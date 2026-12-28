# Semantic index

Talos ships a local semantic code search used by the `search_codebase` tool and
the inspector’s index status. This document covers its data flow, privacy,
performance, fallback behavior, and limitations.

## Data flow

1. **Candidate discovery.** The index walks the workspace, skipping `.git`,
   `.build`, `node_modules`, `DerivedData`, package caches, vendored
   dependencies, and similar generated directories. It accepts source, markup,
   config, and documentation extensions listed in `SemanticIndex.swift`, stops
   after 700 files, skips symbolic links and limits traversal to 100,000 entries.
   Git worktrees exclude ignored, untracked paths using a sandboxed read-only
   Git process. An ignore lookup failure stops indexing. File and directory
   scopes are matched at component boundaries.
2. **Read and filter.** Files larger than 300 KB, binary files containing NUL
   bytes, non-UTF-8 files, and empty files are skipped.
3. **Chunking.** The index plans windows across the file before generating
   embeddings. A typical window spans 40 lines and overlaps the next by 10.
   Longer files use wider windows to keep the final lines searchable within
   the 160-chunk budget. Dense text can shorten a window or reduce its overlap
   to stay within 4,000 characters. A line longer than that is skipped.
   Windows need at least 80 characters, 40 after trimming whitespace, and a
   letter. Each chunk keeps its path and start/end line.
4. **Embedding.** The chunk is embedded locally with
   `NLEmbedding.wordEmbedding(for: .english)` (300 dimensions). Tokens are
   camel-case split, lowercased, looked up individually, and averaged into one
   chunk vector. The embedded text is the relative path plus the first 1,500
   characters of the chunk, so filenames can contribute to relevance. A
   stemmed lexical token set is stored alongside the vector.
5. **Caching.** Vectors live in an actor-isolated, in-memory index keyed by the
   resolved workspace path. Talos also stores them per file in a binary plist
   at `~/Library/Application Support/Talos/semantic-index/<sha256>.plist`, where
   the hash is derived from the workspace path. File size, inode and change
   time validate each entry on the next launch. Empty and binary files can have
   zero-chunk entries so they do not force repeated indexing.
6. **Query.** Talos embeds the query with the same model and ranks each
   matching chunk using the following signals.

   ```text
   lexical = 0.75 × token coverage + 0.25 × IDF-weighted coverage
   base    = 0.40 × cosine
           + 0.35 × lexical
           + 0.08 × file-level IDF coverage
           + 0.05 × path coverage
           + 0.12 × basename coverage
           + 0.10 × declaration score
           + explicit component bonus
   score   = base × source weight
   ```

   Lexical overlap uses lowercased, camel-case-split, stopped, stemmed tokens
   with prefix matching. IDF is computed per file, so rare identifiers such as
   `Ed25519` or `ensureWriteAllowed` outweigh words that appear everywhere.
   File-level coverage rewards a file whose terms are spread across several
   chunks. Short plurals and verb forms such as `logs` and `adds` also
   contribute the three-letter stems `log` and `add`.

   The index extracts declaration names once per chunk. For each name it
   counts exact matches against normalized query terms and keeps the best
   fraction `f`. A single match scores `f`. Two or more matches score
   `f + f²`. For example, a search for “dispatch events” gives more weight
   to `dispatchEvent` than to a chunk containing separate declarations for
   `dispatchMessage` and `EventObserver`. The same extraction runs when
   loading cached chunks. It does not require re-embedding the file.

   An explicit component reference such as “in Keychain” adds 0.30 for the
   matching filename. A standalone matching basename of at least five
   characters adds 0.10 instead. Markdown and text files receive weight 0.80.
   Test files receive weight 0.65 unless the query asks about tests.
   Other source files receive weight 1.

   Talos keeps each file’s best-scoring chunk. The tool returns distinct
   paths, line ranges, scores, and text.
7. **Invalidation.** Each search/status call re-enumerates candidates and
   compares file identity, size and timestamps at nanosecond precision.
   Unchanged chunks are reused from memory or the disk cache. Only changed
   or newly discovered files need fresh embeddings. The
   inspector's **Rebuild Index** action ignores the cache and re-embeds
   everything, then replaces the cache.

## Privacy

- `SemanticIndex` makes no network requests. It uses `Foundation`,
  `NaturalLanguage`, and `CryptoKit` locally.
- Embeddings and chunk text are persisted only in the local cache at
  `~/Library/Application Support/Talos/semantic-index/`. The cache is not
  logged, not included in the audit export, and not exposed by the CLI.
- The cache directory is created with user-only permissions (0700) and each
  file with 0600.
- Deleting the `semantic-index` directory removes every cached vector and chunk;
  the next search rebuilds from the workspace.
- Sessions, tokens, and provider keys are outside the cache.
- Search results returned to the model become part of the prompt, so the
  selected provider still receives the chunk text. The index does not change
  the app’s existing provider/privacy boundary.
- Keys and sessions remain outside the index.

## Performance

Historical measurements used an optimized standalone build of
`SemanticIndex.swift` on this Mac (`/usr/bin/time -l`).

| Workspace / state | Files | Chunks | Startup | Warm query | Cached files | Peak RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Small sample, first run | 3 | 3 | 250 ms | 20 ms | 0 | 21 MB |
| Small sample, cached launch | 3 | 3 | 20 ms | 20 ms | 3 | 21 MB |
| Talos repository, first run | 93 | 975 | 7.3 s | 25 ms | 0 | 65 MB |
| Talos repository, cached launch | 93 | 975 | 0.6 s | 25 ms | 93 | 65 MB |
| Talos repository, one file changed | 93 | 975 | 0.69 s | 25 ms | 92 | 68 MB |

- Word-vector lookup and averaging replaced per-sentence neural inference:
  first-ever indexing dropped from 66.4 s to 7.3 s, and peak memory from
  185 MB to 65 MB.
- The cache turns a 7.3 s launch into 0.6 s and a one-file edit into 0.69 s.
- The Talos cache is 4.8 MB for 93 files / 975 chunks.
- The build runs on a `SemanticIndex` actor, so it does not block the UI thread,
  but a tool call waits for the build before returning its first result.
- The inspector shows “Rebuilding…” during an explicit rebuild and reports the
  number of files reused from cache.
- Cache writes are best-effort; failure to read or write it falls back to
  embedding from source.

## Evaluation

`make semantic-eval` runs a fixed 20-query regression set over the Talos
workspace (`apps/macos/Tools/SemanticEval`). `make semantic-heldout` runs 15
queries written afterwards. Both sets now serve as regression tests. The
fixture directory is skipped by the index so it cannot rank itself.

The December 2026 run on the Talos workspace produced these results.

```text
authored 20-query set     TOP1 20/20 · TOP3 20/20 · MRR 1.000
held-out 15-query set     acceptable TOP1 15/15 · primary 12/15 · TOP3 15/15 · MRR 1.000
```

The first held-out run scored 10/15 acceptable and exposed duplicate file hits,
flat token weighting, and missing declaration names. The fixes are described in
`HELDOUT_EVAL.md`, together with the three remaining primary-file ambiguities.

The queries and relevance sets are documented in
`apps/macos/Tools/SemanticEval/README.md` and `HELDOUT_EVAL.md`. This is a
regression set, not an independent benchmark; relevance sets include every file
that implements a piece of the behaviour, and the held-out set reports the most
specific file separately.

## Fallback behavior

- If `NLEmbedding.wordEmbedding(for: .english)` is unavailable, status reports
  `unavailable`, search returns “On-device word embeddings are unavailable for
  this language. Use search_files instead.”, and no index is built.
- If no supported files are found, status reports 0 chunks and search returns
  “No semantic matches”.
- Files that fail to read, are binary, are too large, or are not UTF-8 are
  skipped silently rather than failing the whole index.
- A missing, corrupt, or older-version cache is ignored and rebuilt. Cache
  write failures do not fail a search.
- Disabling semantic search in Settings removes `search_codebase` from the tool
  prompt and returns a clear disabled error.
- Exact strings, symbols, and paths should still use `search_files` or the LSP
  tools; semantic search is complementary.

## Limitations

- The word model is English and general-purpose, not trained on code.
  Averaging static word vectors ignores word order and sentence context, so
  nuanced phrasing depends more on the lexical and path terms. This is the
  speed/quality tradeoff; ranking checks are in `SEMANTIC_INDEX.md` history and
  the test suite.
- Word lookups cover vocabulary that exists in the model; unknown identifiers
  still contribute through the lexical score.
- Windows can split functions, types, or markdown sections. Only the first
  1,500 characters of each window contribute to its embedding. Lexical matching
  and declaration extraction use the full window.
- The index covers up to 700 files, 300 KB per file and 160 chunks per file.
  Larger repositories may have files outside the index. Use `search_files` for
  skipped lines, including minified code on lines over 4,000 characters.
- The first-ever index for a workspace still costs the full build (7.3 s for
  the Talos corpus); persistence accelerates later launches and changed-file
  updates only.
- The cache is local per workspace, not shared across workspaces, and grows
  with the indexed text. It is not compressed.
- Stale detection compares file paths, sizes, inodes and nanosecond change times.
- Cache format changes require a version bump; older caches are discarded.
- Scores are relative ranking values, not calibrated confidence. A “no match”
  threshold is not applied; the top hits are always returned.
- Only workspace text files are indexed. Attachments, PDFs, MCP resources,
  remote repositories, and binary assets are out of scope.
- An explicit Rebuild Index is all-or-nothing (force re-embed); normal searches
  reuse unchanged files.
- Query cost includes a full candidate enumeration for stale detection on every
  search.
