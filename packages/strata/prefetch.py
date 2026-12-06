#!/usr/bin/env python3
"""Strata prefetch for NixOS: download, verify and prepare the model files, then emit a run config.

    strata-prefetch --table-json strata-table.json --family swift --model IQ2_XS --context 32768 \
        --data-dir /var/lib/strata --emit-config /var/lib/strata/config.json --engine .../bin/strata

Everything about the models -- the repositories, the pinned revisions, the file names, the sizes, the
sha256 values, the contexts that can be asked for and the picture reader's limits -- comes from
--table-json.  Nix parses upstream setup.py's own tables once at eval time, so this script keeps no
copy of them and cannot drift from the pinned source.

Steps (each skipped when already done):
  1. download shard 1 and the picture reader's mmproj from Hugging Face (resumable, size-verified)
  2. download shard 2 into models/sha256 by its hash: every quant's shard 2 is the same 28.8 GB file,
     so switching quant costs nothing, and the model folder keeps a symlink under its pinned name
  3. build the pack with upstream tools (iq_pack.py: tensors + tokenizer)
  4. fetch and pack the MTP draft layer (~5 GB, from the original Qwen checkpoint)
  5. write prepared.json and, with --emit-config, the engine run config for terminal/serve/server.py

Qwen4-35B-A3B is the other shape: --family qwen4-35b-a3b --model Compact downloads its .strata build with its
PLE table (and the MTP or Loop file when asked), converts the tokenizer, and writes the config for the
`strata-q4-lite` engine.  Nothing is packed; the engine reads the .strata file as published.

No model weights are installed by nix: they live in --data-dir.  A fully prepared
data dir needs no network (the .done marks short-circuit every download).
"""
from __future__ import annotations

import argparse
import concurrent.futures
import fcntl
import hashlib
import json
import os
import shutil
import stat
import struct
import subprocess
import sys
import threading
import time
import urllib.request
from pathlib import Path

SHARE = Path(os.environ.get("STRATA_SHARE", "")) if os.environ.get("STRATA_SHARE") else None
if SHARE is None:
    sys.exit("strata-prefetch: STRATA_SHARE is not set (run it through the strata package's wrapper)")

TOOLS = SHARE / "terminal" / "tools"
DATA = SHARE / "terminal" / "data"
sys.path.insert(0, str(TOOLS))

HF_TOKEN_ENV = ("HF_TOKEN", "HUGGING_FACE_HUB_TOKEN")
SHA_DIR = "sha256"
AMD_VENDOR = "0x1002"

# the pack's experts.bin and the MTP draft layer are built by the upstream tools, so the table cannot
# size them; room for them is kept on the disk gate
HEADROOM = 8 * (1 << 30)


def say(msg=""):
    print(msg, flush=True)


def fail(msg, hint=None):
    say(f"[strata-prefetch] ERROR: {msg}")
    if hint:
        say(f"  {hint}")
    sys.exit(1)


def ok(msg):
    say(f"[strata-prefetch] ok: {msg}")


def done(path: Path, want=None) -> bool:
    marker = path.with_name(path.name + ".done")
    if not marker.exists():
        return False
    if want is None:
        return True
    try:
        marked, size, mtime = marker.read_text(encoding="utf-8").strip().split()
        st = path.stat()
        return marked == want and int(size) == st.st_size and int(mtime) == st.st_mtime_ns
    except (OSError, ValueError):
        return False


def mark(path: Path, want=None):
    if want:
        st = path.stat()
        text = f"{want} {st.st_size} {st.st_mtime_ns}"
    else:
        text = time.strftime("%Y-%m-%d %H:%M")
    write_file(path.with_name(path.name + ".done"), text)


def source_stamp(path: Path, source_id) -> bool:
    """The artifact at `path` was derived from this pinned source tree (no stamp: yes when unasked)."""
    if not source_id:
        return True
    try:
        return path.is_file() and path.read_text(encoding="utf-8").strip() == source_id
    except OSError:
        return False


def stamp_source(path: Path, source_id) -> None:
    if source_id:
        write_file(path, source_id + "\n")


def load_table(path) -> dict:
    """The eval-time parse of upstream setup.py's tables, written by the Nix module."""
    if not path:
        fail("--table-json is needed", "the Nix module writes it from the pinned strata source")
    try:
        with open(path, encoding="utf-8") as f:
            table = json.load(f)
    except (OSError, ValueError) as e:
        fail(f"cannot read --table-json {path} ({e})", "regenerate it: it is the eval-time parse of setup.py")
    for key in ("families", "quants", "contexts", "vision"):
        if key not in table:
            fail(f"--table-json {path} has no '{key}'", "regenerate it from the pinned strata source")
    return table


def token_headers() -> dict:
    tok = ""
    for env in HF_TOKEN_ENV:
        if os.environ.get(env):
            tok = os.environ[env]
    return {"Authorization": f"Bearer {tok}", "User-Agent": "strata-nix"} if tok else {"User-Agent": "strata-nix"}


def sha256_of(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 22), b""):
            h.update(b)
    return h.hexdigest()


def sha_ok(path: Path, want: str) -> bool:
    return sha256_of(path) == want


def named_by_hash(dst: Path, want) -> bool:
    """A pool copy is stored under its own hash: being there under that name is the check, so a
    prepared shard 2 is not re-hashed at every start (28.8 GB costs about a minute)."""
    return bool(want) and dst.parent.name == SHA_DIR and dst.name == want + ".gguf"


def head_size(url: str, headers: dict) -> int:
    for attempt in range(5):
        try:
            req = urllib.request.Request(url, method="HEAD", headers=headers)
            return int(urllib.request.urlopen(req, timeout=60).headers.get("Content-Length", 0))
        except OSError as e:
            if attempt == 4:
                fail(f"cannot reach {url.split('/')[2]} ({e})", "check the network and run again (everything else is kept)")
            time.sleep(5)
    return 0


def chunk_bounds(total: int, parts: int) -> list:
    """The byte ranges to fetch at once. An unknown size stays one stream (the ranges need a total)."""
    if total <= 0 or parts <= 1:
        return [(0, total)]
    size = -(-total // parts)
    return [(i * size, min(total, (i + 1) * size)) for i in range(parts) if i * size < total]


def open_stage(dst: Path, total: int, parts: int) -> Path:
    """The folder a download in progress lives in, one file per range.  A single-file .part left by the
    older single-stream script becomes its first chunk, so a download that is half way through resumes."""
    stage = Path(str(dst) + ".part")
    if stage.is_file():
        legacy = Path(str(dst) + ".part-legacy")
        stage.rename(legacy)
        stage.mkdir(parents=True, exist_ok=True)
        legacy.rename(stage / "chunk0")
    else:
        stage.mkdir(parents=True, exist_ok=True)
    meta = stage / "total"
    if total:
        if meta.exists() and meta.read_text(encoding="utf-8").strip() != str(total):
            fail(f"{dst.name}: the download in progress was for a different file ({meta.read_text(encoding='utf-8').strip()} bytes)",
                 "delete the .part folder and run again")
        meta.write_text(str(total))
    layout = stage / "parts"
    if layout.exists() and layout.read_text(encoding="utf-8").strip() != str(parts):
        fail(f"{dst.name}: the download in progress used {layout.read_text(encoding='utf-8').strip()} ranges, not {parts}",
             "delete the .part folder and run again (the chunks would be stitched out of order)")
    layout.write_text(str(parts))
    return stage


class Progress:
    """Bytes so far, printed at most every 10 s, shared by the ranges of one download."""

    def __init__(self, what: str, total: int):
        self.what, self.total, self.have, self.last, self.lock = what, total, 0, 0.0, threading.Lock()

    def add(self, n: int):
        with self.lock:
            self.have += n
            if time.time() - self.last > 10:
                self.last = time.time()
                size = (f"{self.have / 1e9:6.2f} / {self.total / 1e9:.2f} GB ({100 * self.have / self.total:.0f}%)"
                        if self.total else f"{self.have / 1e6:7.1f} MB")
                print(f"\r  {self.what}: {size}   ", end="", flush=True)


def fetch_range(url: str, headers: dict, path: Path, start: int, end: int, prog: Progress, ranges=True):
    """One byte range, appended to `path` (the file's size is how far that range got), retried the way the
    single stream was.  Every range needs a 206 answer; a single stream takes the whole response as it is,
    which is what a server that ignores Range sends."""
    want = end - start
    have = path.stat().st_size if path.exists() else 0
    if have > want:
        fail(f"{path.name} is longer than its range ({have:,} of {want:,} bytes)",
             "delete the .part folder and run again")
    if not want:
        return
    for attempt in range(30):
        try:
            req = urllib.request.Request(url, headers={**headers, "Range": f"bytes={start + have}-{end - 1}"})
            with urllib.request.urlopen(req, timeout=120) as r:
                if r.status != 206:
                    if ranges:
                        fail(f"{url.split('/')[2]} does not answer Range requests", "run it with --parts 1")
                    want = end
                    have = 0
                    path.write_bytes(b"")
                with open(path, "ab" if have else "wb") as f:
                    while have < want:
                        b = r.read(8 << 20)
                        if not b:
                            break
                        f.write(b)
                        have += len(b)
                        prog.add(len(b))
            if have == want:
                return
        except OSError as e:
            print()
            say(f"  download interrupted ({e}); retrying in 10 s ...")
            time.sleep(10)
    if have != want:
        fail(f"could not finish {path.name} ({have:,} of {want:,} bytes)",
             "check the network and run again (the download resumes)")


def fetch_stream(url: str, headers: dict, path: Path, prog: Progress):
    """The one download whose size the table does not give: read to the end of the response."""
    for attempt in range(30):
        try:
            req = urllib.request.Request(url, headers=headers)
            with urllib.request.urlopen(req, timeout=120) as r, open(path, "wb") as f:
                while True:
                    b = r.read(8 << 20)
                    if not b:
                        break
                    f.write(b)
                    prog.add(len(b))
            return
        except OSError as e:
            print()
            say(f"  download interrupted ({e}); retrying in 10 s ...")
            time.sleep(10)
    fail(f"could not download {path.name}", "check the network and run again")


def stitch(stage: Path, dst: Path, chunks: list, total: int):
    """The ranges in order into the final file, each deleted as soon as it has been copied: the disk holds
    one copy plus the largest range, not two copies of a 28.8 GB shard."""
    with open(dst, "wb") as out:
        for p in chunks:
            with open(p, "rb") as f:
                shutil.copyfileobj(f, out, 1 << 24)
            p.unlink()
        out.flush()
        os.fsync(out.fileno())
    shutil.rmtree(stage, ignore_errors=True)


def write_file(path: Path, text: str) -> None:
    """Write a file this run owns, through a temporary file and an atomic rename: a server reading it never
    sees half a config.  A copy left in the data dir by a run under another user (a hand-run of the
    downloader, or one under a different umask) cannot be truncated by the service, but the directory decides
    who may replace it, so an unwritable target is unlinked and written anew."""
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    try:
        tmp.write_text(text, encoding="utf-8")
        os.replace(tmp, path)
    except PermissionError:
        tmp.unlink(missing_ok=True)
        path.unlink(missing_ok=True)
        tmp.write_text(text, encoding="utf-8")
        os.replace(tmp, path)


def download(url: str, dst: Path, what: str, token=None, want=None, total=None, parts=4) -> None:
    """Resumable download with the size from the pinned table (a .done mark short-circuits).
    `want` is the sha256 the file is checked against: the picture reader's mmproj, and both model shards.
    The mark records the digest, size and mtime it was checked at, so a prepared file is hashed once and a
    replaced one is still noticed."""
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.exists() and done(dst):
        if want and not done(dst, want):
            if not sha_ok(dst, want):
                fail(f"{what}: on disk but its sha256 is not the published one", "delete it and run again")
            mark(dst, want)
        ok(f"{what} already present")
        return
    headers = token_headers()
    if token:
        headers["Authorization"] = f"Bearer {token}"
    head = head_size(url, headers)
    if total and head and head != total:
        fail(f"{what}: the repository serves {head:,} bytes, the pinned table says {total:,}",
             "the pinned strata source no longer matches the files it downloads: re-pin the strata input")
    total = total or head
    if dst.exists() and total and dst.stat().st_size == total:
        if want and not named_by_hash(dst, want) and not sha_ok(dst, want):
            fail(f"{what}: already the right size but its sha256 is not the published one",
                 "delete it and run again")
        mark(dst, want)
        ok(f"{what} already present")
        return
    stage = open_stage(dst, total, parts)
    prog = Progress(what, total)
    bounds = chunk_bounds(total, parts)
    names = [stage / f"chunk{i}" for i in range(len(bounds))]
    if total <= 0:
        fetch_stream(url, headers, names[0], prog)
    elif len(bounds) == 1:
        fetch_range(url, headers, names[0], 0, bounds[0][1], prog, ranges=parts > 1)
    else:
        say(f"  {what}: {len(bounds)} ranges at once")
        with concurrent.futures.ThreadPoolExecutor(len(bounds)) as ex:
            futures = [ex.submit(fetch_range, url, headers, names[i], s, e, prog, True)
                       for i, (s, e) in enumerate(bounds)]
            for f in concurrent.futures.as_completed(futures):
                f.result()
    print()
    stitch(stage, dst, names, total)
    if total and dst.stat().st_size != total:
        fail(f"could not finish downloading {dst.name}", "check the network and run again (the download resumes)")
    if want and not sha_ok(dst, want):
        dst.unlink()
        fail(f"{dst.name}: the sha256 does not match the published one", "delete it and run again")
    mark(dst, want)
    ok(f"{what} downloaded")


def pool_path(models: Path, sha: str) -> Path:
    """Where a shard 2 lives: models/sha256/<sha>.gguf, one copy for every quant (setup.py pins the same
    bytes for all of them), linked into the model folder under its pinned name."""
    return models / SHA_DIR / (sha + ".gguf")


def adopt_pool(dst: Path, store: Path) -> None:
    """Move a shard 2 that is already on disk under its own name into the pool (a rename, not a copy).
    The legacy copy is hashed even without a .done mark, so a complete download from the older layout is
    adopted instead of fetched again."""
    want = store.name[:-len(".gguf")] if store.name.endswith(".gguf") else None
    if dst.is_symlink():
        if Path(os.readlink(dst)) == store:
            return
        dst.unlink()
    elif dst.exists():
        if not want or not sha_ok(dst, want):
            if done(dst):
                fail(f"{dst.name}: on disk but its sha256 is not the published one", "delete it and run again")
            dst.unlink()  # a partial file from the single-file layout: the pool copy is downloaded fresh
            return
        if store.exists():
            return
        store.parent.mkdir(parents=True, exist_ok=True)
        shutil.move(str(dst), str(store))
        mark(store, want)
        ok(f"{dst.name} moved into the hash pool: {store}")


def link(dst: Path, store: Path):
    if dst.is_symlink() and os.readlink(dst) == str(store):
        return
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.exists() or dst.is_symlink():
        dst.unlink()
    os.symlink(store, dst)


def check_shard(shard: Path) -> None:
    """The shard is present and whole: its header must not name tensors running past the file's end."""
    import gguf_reader as G
    if not shard.exists():
        fail(f"missing {shard}")
    try:
        g = G.GGUFFile(shard)
    except (ValueError, struct.error) as e:
        fail(f"{shard.name} is not a whole GGUF shard ({e})", "delete it and run again")
    need = g.data_start + max((t.offset + (t.expected_bytes() or 0) for t in g.tensors), default=0)
    if shard.stat().st_size < need:
        fail(f"{shard.name} is short: {shard.stat().st_size:,} of {need:,} bytes",
             "delete it and run again (or put a whole shard into --gguf-dir)")


def run_tool(script: str, *args, env=None) -> None:
    cmd = [sys.executable, str(TOOLS / script), *(str(a) for a in args)]
    say("  > " + " ".join(cmd[2:]))
    r = subprocess.run(cmd, env=env)
    if r.returncode != 0:
        fail(f"{script} failed (exit {r.returncode})")


def mem_total_gb() -> float:
    for line in open("/proc/meminfo"):
        if line.startswith("MemTotal"):
            return int(line.split()[1]) * 1024 / 2**30
    return 0.0


def read_sysfs(path: Path) -> str | None:
    """A sysfs file's text, None when it cannot be read: the kernel refuses the amdgpu files to a service that
    is not allowed the DRM devices (DevicePolicy=closed without DeviceAllow), and that only means the card
    cannot be asked - never a reason to fail the run (upstream's setup.py skips them the same way)."""
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None


def read_kv(path: Path) -> dict | None:
    """amdgpu's sysfs property files: 'key value' one per line.  None when the file is refused."""
    text = read_sysfs(path)
    if text is None:
        return None
    out = {}
    for line in text.splitlines():
        parts = line.split()
        if len(parts) == 2:
            out[parts[0]] = parts[1]
    return out


def vram_mib_of(path: Path) -> int | None:
    """mem_info_vram_total is in bytes, amdgpu reports it for a card amdgpu has bound."""
    text = read_sysfs(path)
    try:
        return int(text.strip()) // (1 << 20) if text else None
    except ValueError:
        return None


def amd_vram() -> tuple[list[int], Path | None]:
    """The AMD cards' VRAM in MiB, in the order HIP numbers them: the KFD topology nodes with SIMDs, in node
    order, the same reading upstream setup.py uses (there is no rocm-smi here, and upstream never runs it).
    Without KFD (amdgpu not loaded, the card not KFD-visible, or the files refused to this service), the DRM
    cards with AMD's vendor id.  The second value is the file that was refused, when one was."""
    out = []
    refused = None
    nodes = Path("/sys/class/kfd/kfd/topology/nodes")
    try:
        listed = sorted((n for n in nodes.iterdir() if n.name.isdigit()), key=lambda p: int(p.name))
    except OSError:
        listed = []
    for node in listed:
        props = read_kv(node / "properties")
        if props is None:
            refused = node / "properties"
            continue
        if int(props.get("simd_count") or 0) == 0:
            continue
        minor = props.get("drm_render_minor")
        if minor is None:
            continue
        mib = vram_mib_of(Path(f"/sys/class/drm/renderD{minor}/device/mem_info_vram_total"))
        if mib:
            out.append(mib)
    if out:
        return out, None
    for card in sorted(Path("/sys/class/drm").glob("card[0-9]*")):
        vendor = read_sysfs(card / "device" / "vendor")
        if vendor is not None and vendor.strip() == AMD_VENDOR:
            mib = vram_mib_of(card / "device" / "mem_info_vram_total")
            if mib:
                out.append(mib)
    return out, refused


def nvidia_smi() -> str | None:
    found = shutil.which("nvidia-smi")
    for cand in (found, "/run/current-system/sw/bin/nvidia-smi", "/usr/bin/nvidia-smi"):
        if cand and os.path.exists(cand):
            return cand
    return None


def nvidia_vram(gpu: str | None) -> int | None:
    smi = nvidia_smi()
    if smi is None:
        return None
    cmd = [smi, "--query-gpu=memory.total", "--format=csv,noheader,nounits"]
    if gpu:
        # nvidia-smi -i and the engine's CUDA_DEVICE_ORDER=PCI_BUS_ID number the cards alike
        cmd += ["-i", gpu.split(",")[0].strip()]
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
    except OSError:
        return None
    if r.returncode != 0:
        return None
    values = [int(v) for v in r.stdout.splitlines() if v.strip().isdigit()]
    return max(values) if values else None


def vram_mib(gpu: str | None) -> int | None:
    """The card's VRAM in MiB: the --gpu card when one is named, else the card with the most (the engine's
    own pick).  None when nothing can be asked.  The amdgpu sysfs files are read first: an AMD box has no
    nvidia-smi, and the engine's HIP order is the KFD node order."""
    cards, refused = amd_vram()
    if cards:
        if gpu:
            try:
                return cards[int(gpu.split(",")[0].strip())]
            except (ValueError, IndexError):
                say(f"[strata-prefetch] --gpu {gpu}: the card is not among the {len(cards)} AMD cards in the KFD topology")
                return None
        return max(cards)
    if refused is not None:
        say(f"[strata-prefetch] the kernel refuses {refused} to this service (Operation not permitted: it needs "
            f"DeviceAllow=char-drm and char-kfd), so the card's memory cannot be asked here")
    return nvidia_vram(gpu)


def resolve_vision(asked: str, gpu: str | None, vision: dict) -> str:
    """'auto' -> the GPU reader on a card of 24 GB of VRAM or more, the CPU reader below (upstream's rule);
    what was asked for otherwise, kept as it is."""
    min_mib = vision["gpuMinVramMiB"]
    if asked != "auto":
        mib = vram_mib(gpu)
        if asked == "gpu" and mib is not None and 0 < mib < min_mib:
            say(f"[strata-prefetch] images: the GPU reader keeps about {vision['gpuReserveMiB']} MB of VRAM that a "
                f"{mib / 1024:.0f} GB card would use for experts; kept as asked (--vision cpu reads on the CPU instead)")
        return asked
    mib = vram_mib(gpu)
    if mib is None:
        say(f"[strata-prefetch] images: nothing to ask the card's memory (no readable amdgpu sysfs files, no "
            f"nvidia-smi); the CPU reader it is (--vision gpu asks for the GPU reader instead)")
        return "cpu"
    mode = "gpu" if mib >= min_mib else "cpu"
    say(f"[strata-prefetch] images: the {mode} reader (the card has {mib / 1024:.1f} GB of VRAM)")
    return mode


def vision_threads(vision: dict) -> int:
    """The CPU reader's threads: one per physical core (half the logical ones), at most the cap upstream sets."""
    return max(1, min((os.cpu_count() or 8) // 2, vision["threadsCap"]))


def free_of(path: Path) -> int:
    """Free space on the filesystem that will hold `path`: a data dir that is not there yet is measured
    on the closest parent, so the gate works before the first run and in a dry run."""
    p = path
    while not p.exists():
        p = p.parent
    return shutil.disk_usage(p).free


def gate_space(data: Path, plan: list, report=False, headroom=HEADROOM,
               room="the pack and the MTP draft layer") -> None:
    """The disk has to hold what is still missing.  A parallel download peaks at one copy plus its largest
    range (the ranges are copied out of the .part folder one by one), plus `headroom` of room for what the
    table cannot size (Flash-Next: the pack and the MTP draft layer)."""
    need = 0
    for item in plan:
        dst = item["dst"]
        # A complete file without its .done mark is still complete: `download` size-checks it and marks it.
        present = dst.exists() and (done(dst) or (item["total"] and dst.stat().st_size == item["total"]))
        if present:
            continue
        need += item["total"]
        if item["parts"] > 1 and item["total"] > 0:
            need += -(-item["total"] // item["parts"])
    free = free_of(data)
    if report:
        say(f"  disk: {free / 1e9:.1f} GB free in {data}, {need / 1e9:.1f} GB to download"
            f" (+{headroom / 1e9:.0f} GB of room for {room})")
    if need + headroom > free:
        fail(f"{data} has {free / 1e9:.1f} GB free: {need / 1e9:.1f} GB to download, plus {headroom / 1e9:.0f} GB "
             f"for {room}",
             "free disk, pick a smaller --model, point --data-dir at a filesystem with room, "
             "or delete models you no longer serve (the models/sha256 pool is shared by every quant)")


def plan_shards(fam: dict, a, table: dict, models: Path) -> tuple[list, list]:
    """The shard downloads and the paths the model folder must have.  Both shards are verified against their
    pinned sha256; shard 2 goes to the hash pool, so the paths keep the pinned name as a symlink."""
    base = "https://huggingface.co/" + fam["repo"] + "/resolve/" + fam["revision"] + "/"
    if fam["quantFolder"]:
        base += a.model + "/"
    entries = fam["quants"].get(a.model)
    if entries is None:
        fail(f"the {a.family} family publishes no files for {a.model}",
             f"the {a.family} family has: {', '.join(sorted(fam['quants']))}")
    plan, paths = [], []
    for i in (1, 2):
        name = fam["file"].format(q=a.model, i=i)
        e = entries.get(str(i))
        if e is None:
            fail(f"the pinned table has no shard {i} for {a.family}/{a.model}")
        dst = models / name
        plan.append({"url": base + name, "dst": pool_path(models, e["sha256"]) if i == 2 else dst,
                     "what": f"{a.family}/{a.model} shard {i}", "want": e["sha256"],
                     "total": e["bytes"], "parts": a.parts, "link": dst if i == 2 else None})
        paths.append(dst)
    return plan, paths


def qwen4_files(fam: dict, a) -> list:
    """The files one Qwen4 choice needs, in download order: the build, the PLE n-gram table it reads beside it,
    then the MTP sidecar or the Loop file (upstream qwen4_family.files_of).  Loop stands the draft layer down,
    so its sidecar is neither downloaded nor counted."""
    names = [fam["builds"][a.model], fam["ple"][a.ple]]
    if a.mtp != "off" and a.loop != "on":
        names.append(fam["mtp"])
    if a.loop == "on":
        names.append(fam["loop"])
    return names


def qwen4_plan(fam: dict, a, models: Path) -> list:
    """The downloads of one Qwen4 choice, every one pinned by size and sha256 in the eval-time table."""
    plan = []
    for name in qwen4_files(fam, a):
        e = fam["files"].get(name)
        if e is None:
            fail(f"the pinned Qwen4 table has no {name}", "it is parsed from terminal/strata_control/qwen4_family.py")
        plan.append({"url": fam["repo"] + "/" + name, "dst": models / name, "what": name,
                     "want": e["sha256"], "total": e["bytes"], "parts": a.parts, "link": None})
    return plan


def qwen4_tokenizer(fam: dict, a, pack: Path, token=None) -> Path:
    """The tokenizer directory serve reads: the four published HF files (tokenizer/, pinned by size and sha256)
    converted by upstream tools/strata_tokenizer.py, which writes <pack>/tokenizer/ (pre qwen35)."""
    out = pack / fam["tokenizer"]["dir"]
    raw = pack / (fam["tokenizer"]["dir"] + "-hf")
    ready = (out / "vocab.json").is_file() and (out / "chat_template.jinja").is_file()
    if ready and source_stamp(out / ".source", a.source_id):
        return out
    if out.exists() and not source_stamp(out / ".source", a.source_id):
        shutil.rmtree(out)
    if raw.exists() and not source_stamp(raw / ".source", a.source_id):
        shutil.rmtree(raw)
    for name, e in fam["tokenizer"]["files"].items():
        download(fam["repo"] + "/" + fam["tokenizer"]["dir"] + "/" + name, raw / name,
                 f"tokenizer {name}", token=token, want=e["sha256"], total=e["bytes"], parts=a.parts)
    import strata_tokenizer
    strata_tokenizer.extract_hf(raw, pack, pre=fam["tokenizer"]["pre"])
    stamp_source(out / ".source", a.source_id)
    stamp_source(raw / ".source", a.source_id)
    ok(f"tokenizer: {out}")
    return out


def qwen4_vram_gib(fam: dict, a, ctx: int, weights: int) -> float | None:
    """Upstream qwen4_fit.advise's terms: the build's own weights on the card (the PLE table is read from RAM
    and the disk, never the card), the K/V cache and its indexer, the GDN recurrent state, and the engine's
    working set.  A hint, never a gate: upstream refuses nobody, it only says what to expect.  None when the
    --table-json predates the fit block (an older table is still enough to download)."""
    fit = fam.get("fit")
    if not fit:
        return None
    kv = fit["kvBytesPerToken"].get(a.kv, fit["kvBytesPerToken"]["fp16"])
    return (weights + ctx * (kv + fit["indexerBytesPerToken"]) + fit["gdnStateBytes"]) / 2**30 + fit["workGiB"]


def qwen4_main(a, fam: dict) -> int:
    """Qwen4-35B-A3B's three .strata builds: the build file, its PLE table, the MTP sidecar (or the Loop file),
    the tokenizer converted from the four published HF files, and the run config for `strata-q4-lite`.  Nothing
    is packed here: the engine reads the .strata file as it is, which is why the upstream install spends no
    minutes on iq_pack for this family."""
    if not fam["released"]:
        fail(f"{fam['family']} is not published (the pinned source table says released: false)")
    if a.model not in fam["builds"]:
        fail(f"the Qwen4 family publishes no {a.model} build",
             f"it has: {', '.join(sorted(fam['builds']))}")
    if a.emit_config and not a.engine:
        fail("--emit-config needs --engine")
    ctx = min(a.context, fam["contexts"][-1])
    if ctx != a.context:
        say(f"[strata-prefetch] {a.model} takes up to {fam['contexts'][-1] // 1024}K tokens of context; using that")
    if a.vision != "off":
        say("[strata-prefetch] images: the .strata builds have no picture reader on this engine yet; images stay off")

    data = Path(a.data_dir)
    models = data / "models" / fam["family"]
    pack = data / "packs" / (fam["tag"] + a.model.lower())
    token = Path(a.hf_token_file).read_text(encoding="utf-8").strip() if a.hf_token_file else None
    plan = qwen4_plan(fam, a, models)
    tok_dir = pack / fam["tokenizer"]["dir"]
    tok_ready = ((tok_dir / "vocab.json").is_file() and (tok_dir / "chat_template.jinja").is_file()
                 and source_stamp(tok_dir / ".source", a.source_id))
    gate_space(data, plan, report=a.dry_run, headroom=0 if tok_ready else 1 << 30,
               room="the tokenizer and the download's own copy")

    uses_mtp = a.mtp != "off" and a.loop != "on"
    weights = fam["files"][fam["builds"][a.model]]["bytes"]
    if uses_mtp:
        weights += fam["files"][fam["mtp"]]["bytes"]
    if a.loop == "on":
        weights += fam["files"][fam["loop"]]["bytes"]
    need = qwen4_vram_gib(fam, a, ctx, weights)
    mib = vram_mib(a.gpu)
    if need is not None and mib:
        if need > mib / 1024 - 0.5:
            say(f"[strata-prefetch] WARNING: about {need:.1f} GiB of VRAM for {a.model} at {ctx} tokens "
                f"(kv {a.kv}, mtp {a.mtp}); the card has {mib / 1024:.1f}. A smaller --context or --kv q4_0 "
                f"lowers it (the engine streams what does not fit from RAM, but that is much slower)")
        else:
            say(f"[strata-prefetch] {a.model} at {ctx} tokens: about {need:.1f} GiB of VRAM, the card has {mib / 1024:.1f}")

    # The draft layer is allocated last, out of the VRAM the tier keeps free: too small a reserve ends in
    # "MTP init: cudaMalloc (MTP scratch + KV): out of memory" and the whole start fails.
    if uses_mtp:
        keep = a.vram_reserve or 1000   # the engine raises its own 640 MiB to 1000 while the draft layer is on
        say(f"[strata-prefetch] the draft layer is built out of the {keep} MiB kept free (--vram-reserve) once the "
            f"experts took the card: {fam['files'][fam['mtp']]['bytes'] / 2**20:.0f} MiB of weights, plus its "
            f"scratch, its K/V and a copy of the embedding rows")
        if keep < 2048:
            say(f"[strata-prefetch] WARNING: it needs about 850 MiB all told, so {keep} MiB is tight: on a 16 GB "
                "card whose experts already fill the card it ended in 'MTP init: cudaMalloc (MTP scratch + KV): "
                "out of memory' and the start failed; 2048 MiB is what such a card needed")

    # The engine decides the expert split at every start (what fits on the card above the reserve, the rest in
    # pinned RAM, then the file).  Nothing here can size it: what the tier does is printed in its own log.
    engine_log = data / ("engine-" + fam["tag"] + a.model.lower() + ".log")
    say(f"[strata-prefetch] the engine reports the split it settled on at every start ({a.model}: 'experts: N in "
        f"VRAM, M in pinned host memory, ranked by STRP profile') in {engine_log}")

    if a.dry_run:
        say(f"[strata-prefetch] plan for {fam['family']}/{a.model} (context {ctx}, kv {a.kv}, mtp {a.mtp}, "
            f"loop {a.loop}, vram reserve {a.vram_reserve or 'the engine default'}, "
            f"{a.parts} ranges per download):")
        for it in plan:
            say(f"  {it['what']}\n    {it['url']}\n    into {it['dst']}\n    sha256 {it['want']}\n    {it['total'] / 1e9:.2f} GB")
        say(f"  then: the tokenizer in {pack / fam['tokenizer']['dir']} (tools/strata_tokenizer.py)")
        if a.loop == "on":
            say("  (Loop is on: the draft layer stands down while it is, the engine's own rule)")
        return 0

    for it in plan:
        download(it["url"], it["dst"], it["what"], token=token,
                 want=it["want"], total=it["total"], parts=a.parts)
    tok = qwen4_tokenizer(fam, a, pack, token=token)

    args = ["--native", str(models / fam["builds"][a.model]),
            "--ple-gguf", str(models / fam["ple"][a.ple]),
            "--max-ctx", str(ctx), "--kv", a.kv]
    if a.gpu:
        args += ["--device", a.gpu.split(",")[0].strip()]
    if a.vram_reserve > 0:
        # the Flash-Next spelling (--vram-reserve-mib) is not this engine's: it takes the reserve in MiB as
        # --vram-reserve, and it is what the draft layer's weights, scratch and K/V are allocated from
        args += ["--vram-reserve", str(a.vram_reserve)]
    args += a.extra_arg
    cfg = {"exe": a.engine, "args": args, "cwd": str(SHARE), "tokenizer": str(tok),
           "model_name": fam["tag"] + a.model.lower(), "arch": fam["arch"],
           "log": str(data / f"engine-{fam['tag']}{a.model.lower()}.log"),
           "backend": a.backend or "hip", "effort": a.effort,
           "thinking": "off" if a.effort == "off" else "on"}
    if a.loop == "on":
        # the Loop stands in for the draft layer on this engine (qwen4_family.loop_drops_mtp): no qwen4_mtp
        cfg["qwen4_loop"] = str(models / fam["loop"])
        cfg["loop_direct_t1"] = True
    elif uses_mtp:
        # serve turns the sidecar into `--mtp FILE --spec 2` at the start (qwen4_family.mtp_engine_args)
        cfg["qwen4_mtp"] = str(models / fam["mtp"])
        cfg["qwen4_mtp_mode"] = "on" if a.mtp == "on" else "auto"
    if a.host:
        cfg["host"] = a.host
    if a.api_key_file:
        cfg["api_key"] = Path(a.api_key_file).read_text(encoding="utf-8").strip()
    if a.sampling_json:
        cfg["sampling"] = json.loads(Path(a.sampling_json).read_text(encoding="utf-8"))
    if a.mcp_json:
        cfg["mcp_servers"] = json.loads(Path(a.mcp_json).read_text(encoding="utf-8"))
    if a.parallel is not None and a.parallel >= 2:
        cfg["parallel"] = a.parallel

    prepared = {"args": args, "tokenizer": str(tok), "model_name": cfg["model_name"], "arch": fam["arch"],
                "context": ctx, "mtp": a.mtp, "loop": a.loop, "vram_reserve": a.vram_reserve or None}
    write_file(data / f"prepared-{fam['tag']}{a.model.lower()}.json", json.dumps(prepared, indent=1))
    ok(f"prepared: model={models / fam['builds'][a.model]} tokenizer={tok} context={ctx}")

    if a.emit_config:
        out = Path(a.emit_config)
        write_file(out, json.dumps(cfg, indent=1))
        if a.api_key_file or a.mcp_json:
            os.chmod(out, stat.S_IRUSR | stat.S_IWUSR)
        ok(f"config written: {out}")
    return 0


def main() -> int:
    pre = argparse.ArgumentParser(add_help=False)
    pre.add_argument("--table-json")
    table = load_table(pre.parse_known_args()[0].table_json)
    vision = table["vision"]

    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--table-json", required=True,
                    help="the eval-time parse of upstream setup.py's tables, written by the Nix module")
    ap.add_argument("--family", default="swift",
                    choices=sorted([*table["families"], table["qwen4"]["family"]]))
    ap.add_argument("--model", default="IQ2_XS",
                    choices=sorted([*table["quants"], *table["qwen4"]["builds"]]))
    ap.add_argument("--context", type=int, default=32768,
                    choices=sorted(set(table["contexts"]) | set(table["qwen4"]["contexts"])))
    ap.add_argument("--data-dir", required=True)
    ap.add_argument("--source-id",
                    help="the pinned Strata source tree: derived packs and tokenizers stamped with it are rebuilt when it changes")
    ap.add_argument("--gguf-dir", help="a directory holding the family's shard files already downloaded")
    ap.add_argument("--low-ram", choices=["on", "off"], help="default: on when the experts would not fit the RAM")
    ap.add_argument("--vision", choices=["off", "auto", "cpu", "gpu"], default="auto",
                    help=f"images: auto picks the GPU reader from {vision['gpuMinVramMiB'] / 1024:.1f} GB of VRAM, "
                         "the CPU reader below")
    ap.add_argument("--vision-exe", help="the packaged CPU picture reader (strata-vision)")
    ap.add_argument("--vision-hip-exe", help="the packaged GPU picture reader (strata-vision-hip); used when the reader runs on the card")
    ap.add_argument("--parts", type=int, default=4,
                    help="byte ranges fetched at once for one download (1 = a single stream)")
    ap.add_argument("--kv-resident", type=int, default=32768,
                    help="the KV kept resident for a context of 65536 or more with the experts in RAM (0 turns it off)")
    ap.add_argument("--spec", type=int, default=4, help="the engine's --spec (draft tokens verified per step)")
    ap.add_argument("--spec-min-p", type=float, default=0.5, help="the engine's --spec-min-p")
    ap.add_argument("--vram-reserve-mib", type=int, default=vision["gpuReserveMiB"],
                    help="VRAM kept free for a GPU picture reader")
    ap.add_argument("--parallel", type=int, metavar="N",
                    help="several requests at once (2-8); written into the config's 'parallel' key, "
                         "which the server turns into the engine's batch slots (it lowers N itself when VRAM is short)")
    ap.add_argument("--emit-config")
    ap.add_argument("--dry-run", action="store_true",
                    help="print what would be downloaded and built, then stop")
    ap.add_argument("--engine")
    ap.add_argument("--backend", choices=["hip", "cuda", "metal", "sycl"],
                    help="the engine's backend, written into the config's 'backend' key: setup writes it too, "
                         "and without it the server reads the card through NVML (no AMD readings) and sizes "
                         "its VRAM decisions as if it were CUDA")
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--gpu")
    ap.add_argument("--api-key-file")
    ap.add_argument("--hf-token-file")
    ap.add_argument("--sampling-json")
    ap.add_argument("--mcp-json")
    ap.add_argument("--extra-arg", action="append", default=[])
    # Qwen4-35B-A3B only (its own engine, its own files): ignored by the Flash-Next families.
    ap.add_argument("--ple", choices=["Q4", "Q8"], default="Q4",
                    help="Qwen4's PLE n-gram table: Q4 (11.5 GB) or Q8_0 (21.8 GB, for a PC whose RAM holds it)")
    ap.add_argument("--mtp", choices=["auto", "on", "off"], default="auto",
                    help="Qwen4's draft layer (the MTP sidecar): auto lets the engine decide at the start")
    ap.add_argument("--loop", choices=["on", "off"], default="off",
                    help="Qwen4's Loop (2 steps, the recurrent-depth adapter): slower, closer to the original")
    ap.add_argument("--kv", choices=["int8", "fp16", "fp8", "k8v4", "q4_0"], default="int8",
                    help="Qwen4's K/V format: int8 is 10.5 KiB a token, fp16 20 KiB (the engine's own default)")
    ap.add_argument("--effort", choices=["off", "low", "high", "xhigh"], default="high",
                    help="Qwen4's thinking effort, written into the config's 'effort' key")
    ap.add_argument("--vram-reserve", type=int, default=0, metavar="MIB",
                    help="Qwen4's --vram-reserve: the VRAM kept free above the experts, which the draft layer "
                         "is built out of (0 leaves the engine's 640 MiB, raised to 1000 with the draft layer)")
    a = ap.parse_args()

    if not a.dry_run:
        data_root = Path(a.data_dir)
        try:
            data_root.mkdir(parents=True, exist_ok=True)
            lock = open(data_root / ".prefetch.lock", "w")
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as e:
            fail(f"another prefetch is already preparing {a.data_dir} ({e})", "wait for it to finish, or stop it")

    if a.family == table["qwen4"]["family"]:
        return qwen4_main(a, table["qwen4"])

    fam, quant = table["families"][a.family], table["quants"][a.model]
    allowed = quant["families"]
    if a.family not in allowed:
        fail(f"{a.model} is only published for: {', '.join(allowed)} (not {a.family})")

    low_ram = (a.low_ram or "auto")
    if low_ram == "auto":
        low_ram = "on" if mem_total_gb() < quant["ramGb"] else "off"

    # images: which reader runs.  A GPU reader is the HIP binary: without one there is nothing to put on the
    # card, so the CPU reader is used and the limits follow it (upstream keeps a CPU fallback for the same reason).
    mode = resolve_vision(a.vision, a.gpu, vision)
    v = fam.get("mmproj") if mode != "off" else None
    if v is not None and not a.vision_exe:
        fail("--vision needs --vision-exe (the packaged CPU picture reader)")
    if mode == "gpu" and not a.vision_hip_exe:
        say("[strata-prefetch] images: no GPU picture reader was given (--vision-hip-exe); the CPU reader reads them")
        mode = "cpu"

    data = Path(a.data_dir)
    models = data / "models"
    pack = data / "packs" / (fam["tag"].lower() + a.model.lower())
    mtp = data / "mtp"
    rt = mtp / "rt"

    token = Path(a.hf_token_file).read_text(encoding="utf-8").strip() if a.hf_token_file else None
    plan, shards = [], []
    if a.gguf_dir:
        gdir = Path(a.gguf_dir)
        shards = [gdir / fam["file"].format(q=a.model, i=i) for i in (1, 2)]
        ok(f"using GGUF files from {gdir}")
    else:
        plan, shards = plan_shards(fam, a, table, models)

    mmproj = None
    if v is not None:
        mmproj = models / v["file"]
        plan.append({"url": "https://huggingface.co/" + fam["repo"] + "/resolve/" + fam["revision"] + "/" + v["file"],
                     "dst": mmproj, "what": f"picture reader {v['file']}", "want": v["sha256"],
                     "total": v["bytes"], "parts": a.parts, "link": None})

    # A shard 2 left at its pinned name by the older layout is moved into the hash pool before the plan is
    # gated and downloaded, so a complete legacy copy is not fetched again.
    for it in plan:
        if it["link"]:
            adopt_pool(it["link"], it["dst"])

    pack_ready = ((pack / "native_experts.txt").exists() and (pack / "tokenizer" / "vocab.json").exists()
                  and source_stamp(pack / ".source", a.source_id))
    experts_ready = low_ram != "on" or (pack / "experts.bin").exists()
    mtp_ready = ((rt / "experts.bin").exists() and (rt / "draft_vocab.bin").exists()
                 and source_stamp(rt / ".source", a.source_id))
    headroom = 0 if (pack_ready and experts_ready and mtp_ready) else HEADROOM
    gate_space(data, plan, report=a.dry_run, headroom=headroom)

    if a.dry_run:
        say(f"[strata-prefetch] plan for {a.family}/{a.model} (context {a.context}, vision {mode}, "
            f"parallel {a.parallel or 1}, low-ram {low_ram}, {a.parts} ranges per download):")
        for it in plan:
            say(f"  {it['what']}\n    {it['url']}\n    into {it['dst']}"
                + (f"\n    as {it['link']} (symlink, shared by sha256)" if it["link"] else "")
                + (f"\n    sha256 {it['want']}" if it["want"] else "")
                + f"\n    {it['total'] / 1e9:.2f} GB")
        if not plan:
            say("  (nothing to download)")
        say(f"  then: the pack in {pack} with tools/iq_pack.py"
            + (", then the pack's experts.bin file (low-RAM mode)" if low_ram == "on" else "")
            + f", then the MTP draft layer in {rt}")
        return 0

    for it in plan:
        download(it["url"], it["dst"], it["what"], token=token,
                 want=it["want"], total=it["total"], parts=a.parts)
    for it in plan:
        if it["link"]:
            link(it["link"], it["dst"])
            ok(f"{it['what']} linked: {it['link']} -> {it['dst']}")

    shard1 = shards[0]
    for s in shards:
        check_shard(s)

    # the PLE table's shard: found by scanning the GGUF headers (shard 2 for qwen/coder, 1 for swift)
    import gguf_reader as G
    ple = next((s for s in shards if any(t.name == "per_layer_token_embd.weight" for t in G.GGUFFile(s).tensors)),
               None)
    if ple is None:
        fail("the model has no per_layer_token_embd tensor (is this a Qwen3.8-Flash-Next GGUF?)")

    if not pack_ready:
        if a.source_id and pack.exists() and not source_stamp(pack / ".source", a.source_id):
            shutil.rmtree(pack)
        say("[strata-prefetch] building the pack (iq_pack.py, a few minutes) ...")
        run_tool("iq_pack.py", "--gguf", shard1, "--out", pack)
        stamp_source(pack / ".source", a.source_id)
        ok(f"pack built: {pack}")
    else:
        ok(f"pack already built: {pack}")

    if low_ram == "on":
        if not (pack / "experts.bin").exists():
            say("[strata-prefetch] building the experts.bin file (low-RAM mode, a few minutes) ...")
            run_tool("iq_pack.py", "--gguf", shard1, "--out", pack, "--experts-bin")
        ok("low-RAM mode: the engine maps experts from the pack's experts.bin")

    if not mtp_ready:
        if a.source_id and rt.exists() and not source_stamp(rt / ".source", a.source_id):
            shutil.rmtree(rt)
        say("[strata-prefetch] fetching and packing the MTP draft layer (~5 GB, once) ...")
        run_tool("mtp_fetch.py", "fetch", "--out", mtp)
        run_tool("mtp_pack.py", "--src", mtp, "--experts", "q2_0", "--out", mtp / "mtp-q2_0.gguf")
        run_tool("mtp_rt.py", "--gguf", mtp / "mtp-q2_0.gguf", "--out", rt)
        if not (rt / "draft_vocab.bin").exists():
            shutil.copyfile(DATA / "draft_vocab.bin", rt / "draft_vocab.bin")
        stamp_source(rt / ".source", a.source_id)
        ok(f"MTP ready: {rt}")
    else:
        if not (rt / "draft_vocab.bin").exists():
            shutil.copyfile(DATA / "draft_vocab.bin", rt / "draft_vocab.bin")
        ok(f"MTP already prepared: {rt}")

    args = [
        "--pack", str(pack),
        "--native", str(shard1),
        "--ple-gguf", str(ple),
        "--expert-profile", str(DATA / fam["profile"]),
        "--expert-cache", "auto",
        "--prefill", "auto",
        "--spec", str(a.spec),
        "--spec-min-p", str(a.spec_min_p),
        "--mtp", str(rt),
        "--max-context", str(a.context),
    ]
    if a.context >= 65536 and low_ram != "on" and a.kv_resident > 0:
        args += ["--kv-resident", str(a.kv_resident)]
    if low_ram == "on":
        args += ["--mmap-experts"]
    if a.context > 262144 and not any(x == "--rope-scaling" for x in a.extra_arg):
        # over the trained 262144 the engine wants a scaling that covers it: yarn,
        # factor = final / trained, like upstream setup does.
        # An explicit --rope-scaling among the extra args takes over.
        args += ["--rope-scaling", "yarn", "--rope-scale", f"{a.context / 262144:g}"]
    if mode != "off":
        # the engine flag that turns image input on, and, for a GPU reader, the VRAM the reader needs kept
        # free (upstream setup writes the same reserve; an explicit reserve of the user's own in the extra
        # args takes over)
        args.append("--vision")
        if mode == "gpu" and not any(x == "--vram-reserve-mib" for x in a.extra_arg):
            args += ["--vram-reserve-mib", str(a.vram_reserve_mib)]
    args += a.extra_arg

    vision_block = None
    if v is not None:
        # the run config's vision block (serve/server.py's Vision: exe --mmproj --model [--gpu]
        # [--threads] [--max-tokens]); "model" is the text model's first shard, opened vocab-only.
        # On a card the CPU reader is written as cpu_exe, the fallback the server starts by itself when
        # the HIP reader does not come up (strata_control/vision_reader.py).
        vision_block = {"exe": a.vision_hip_exe if mode == "gpu" else a.vision_exe,
                        "mmproj": str(mmproj), "model": str(shard1), "gpu": mode == "gpu",
                        "max_tokens": vision["gpuMaxTokens"] if mode == "gpu" else vision["cpuMaxTokens"]}
        if mode == "gpu":
            vision_block["cpu_exe"] = a.vision_exe
        else:
            vision_block["threads"] = vision_threads(vision)

    prepared = {"args": args, "tokenizer": str(pack / "tokenizer"), "model_name": fam["name"],
                "context": a.context, "low_ram": low_ram == "on", "vision": mode}
    write_file(data / f"prepared-{fam['tag'].lower()}{a.model.lower()}.json", json.dumps(prepared, indent=1))
    ok(f"prepared: pack={pack} mtp={rt} context={a.context} vision={mode}")

    if a.emit_config:
        if not a.engine:
            fail("--emit-config needs --engine")
        cfg = {"exe": a.engine, "args": args, "tokenizer": prepared["tokenizer"], "model_name": fam["name"],
               "log": str(data / f"engine-{fam['tag'].lower()}{a.model.lower()}.log")}
        if a.backend:
            cfg["backend"] = a.backend
        if a.host:
            cfg["host"] = a.host
        if a.gpu:
            cfg["gpu"] = a.gpu
        if a.api_key_file:
            cfg["api_key"] = Path(a.api_key_file).read_text(encoding="utf-8").strip()
        if a.sampling_json:
            cfg["sampling"] = json.loads(Path(a.sampling_json).read_text(encoding="utf-8"))
        if a.mcp_json:
            cfg["mcp_servers"] = json.loads(Path(a.mcp_json).read_text(encoding="utf-8"))
        if a.parallel is not None and a.parallel >= 2:
            # the server turns this into the engine's batch slots (--batch N), lowering N itself
            # when the card is short of VRAM (serve/server.py's parallel_args / fit_parallel)
            cfg["parallel"] = a.parallel
        if vision_block:
            cfg["vision"] = vision_block
        out = Path(a.emit_config)
        write_file(out, json.dumps(cfg, indent=1))
        if a.api_key_file or a.mcp_json:
            os.chmod(out, stat.S_IRUSR | stat.S_IWUSR)
        ok(f"config written: {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
