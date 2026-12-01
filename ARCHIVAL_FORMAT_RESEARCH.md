#+title: Archival Format Research
#+date: [2025-01-01] parked brainstorm — no decisions made, no code changes

* Problem statement

The SQLite database uses a custom schema (src/cli.rs: ~chunks~, ~refs~,
~commits~, ~directory_index~, ~block_index~, ~block_chunks~). Extracting any
data requires our code + schema knowledge. Bad for an *archive* format: data
archaeologists need stock tools.

Goals for an alternative format:

1. Extractable with stock Linux tools (~tar~, ~zstd~, ~sha256sum~, ~cat~).
2. Keep CDC dedup (space win when files share chunks).
3. Instant introspection — list files/chunks without scanning the whole
   archive.
4. (Aspiration) live FUSE mount.

* Facts established

** zstd internals
- zstd uses Huffman coding (literals) + FSE/tANS (sequences). gzip uses pure
  Huffman (DEFLATE). Encoder picks trees; not user-craftable → custom tree =
  custom codec = burden returns.
- Dedup-like behavior comes from the LZ77 match window (default small,
  ~--long~ up to 128 MiB, max 2 GiB). Valid only within one frame.
- A ~.zst~ file is a concatenation of independent frames. ~zstdcat~ decodes
  all frames in order. Append = append a whole new frame; cannot extend
  inside an existing frame.
- Caveat: listing a ~.tar.zst~ costs a full decompress (stream, no seeking).
  Plain ~tar tf~ is fast because it seeks over member data — impossible in a
  compressed stream.
- zstd *seekable format* (contrib/seekable_format, Rust crate ~zstd-seekable~):
  block index footer, random access. Internally many small frames; standard
  ~zstdcat~ still decodes the concatenation.

** tar semantics
- Uncompressed tar is appendable (~tar -r~); under zstd, append = new frame
  per snapshot.
- No native deletion. Precedent: OCI image layers use whiteout members
  (~.wh.<name>~), later layer wins. Copyable pattern.
- "Empty/device/sparse member as tombstone" examined; sparse/device members
  add no value here — an explicit whiteout member is clearer.

** What SQLite gives us that a stream format loses
- O(1) random reads (B-tree) — FUSE ~read~ at offset.
- Atomic commit / journaling (torn write kills only the last frame in an
  append-only archive; earlier frames intact — acceptable archive semantics).
- Cheap in-place GC ("vacuum") — becomes full rewrite in archive world.
- Cheap CLI ~cp~/~mv~ commits — become frame append or rewrite.
- Concurrency control (locking vs flock).

** What the archive gains
- Aligns with ADR 0001: ~directory_index~/~block_index~ already "materialized
  views, rebuildable". Pushes the same philosophy to its conclusion: chunks +
  manifest canonical, everything else rebuildable. ~rebuild-index~ story
  already exists.
- Archaeology without our code.

* Layout explored (chunk-per-member)

#+begin_example
manifest.cbor          # path → [chunk hashes], mode, size
chunks/<sha256-hex>    # one member per unique chunk (dedup here, not via zstd)
refs/<name>            # text: commit cid
commits/<cid>          # text: parent, tree, timestamp
SHA256SUMS             # whole-member checksums
#+end_example

- Dedup at CDC-chunk level (our real space win); zstd compresses residue only.
- SHA256SUMS doubles as chunk index; "which chunks present" needs zero tooling.

* Adjacent option: IPFS CAR

Content-addressed archive, native to our CIDs; CARv2 has an O(1) index
footer; ~ipfs~ tooling reads it. Downsides: no compression, niche tools, no
tar universality. Loses to ~tar.zst~ on the stated criteria but worth keeping
on the list.

* Answers given (brainstorm session)

| Question                        | Answer                                          |
|---------------------------------+-------------------------------------------------|
| Portability consumer            | Human with stock tools                          |
| Dedup granularity               | Chunk-per-member                                |
| Canonical store                 | SQLite canonical, archive = export snapshot     |
| Live mount                      | FUSE mounts the archive directly                |
| Compression granularity (Q5)    | Unsettled (parked): per-chunk vs per-snapshot frame |

* Open questions / tension

1. *Q3 ⊥ Q4 conflict*: SQLite canonical but FUSE mounts the archive
   directly → two live representations of the same DAG, sync + divergence
   story undefined. Needs resolution before any design work.
2. Compression granularity: per-chunk zstd (random access trivial, worse
   ratio) vs one frame per snapshot (best ratio, needs seekable index).
3. Tombstone semantics: OCI-style whiteouts vs re-emit full tree per frame.
4. Append ordering: does the archive hold full history (frame per snapshot)
   or only latest (rewrite)? Determines whether old refs stay extractable.
5. Crash consistency for "commit → also append frame" dual-write (the
   divergence risk the SQLite-canonical answer introduced).
6. CAR format: evaluate seriously or strike from list?

* Remaining work

1. Resolve the Q3/Q4 tension (canonical store vs what FUSE mounts) —
   prerequisite for any further archival-format design.
2. Decide compression granularity (per-chunk vs per-snapshot frame + seekable
   index).
3. Decide tombstone semantics for deletions (OCI whiteout style or full-tree
   re-emit).
4. Decide append-only history vs latest-only rewrite.
5. Prototype: export current ~repo.db~ → ~tar.zst~ layout, verify
   round-trip (import → identical DAG).
6. Evaluate zstd seekable format / ~zstd-seekable~ crate for the index
   sidecar; benchmark cold-read cost for scattered FUSE reads.
7. Decide: park CAR evaluation or spike it (CID-native, O(1) index, no
   compression).
