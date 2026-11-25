"""Private local file index.

Indexes file names, metadata and extracted text (text files, PDF text, OCR of images) for the folders the user chose and nothing else.
Everything lives in one local SQLite FTS5 database (<support>/file_index/index.db). The only way out is find_file(query), which
returns path, kind, a short snippet and a confidence. Never full contents.

PRIVACY CONTRACT (tested in tools/personal_selftest.py)
  1. Only folders the user added (index_folder / roots.json) are ever read. Nothing outside them, nothing hidden, no symlink escapes.
  2. find_file never returns more than SNIPPET_MAX characters of a file, and never a whole document.
  3. Sensitive hits (ID, passport, tax, medical, keys, secrets) return location, kind and a redacted label only. The text of such
     a file is never put in a snippet in any mode.
  4. Egress. Tool results go into the model's context, which may be a cloud model. So by default (egress "cloud") every snippet is
     also masked (digit runs, emails, long mixed tokens) and is a summary-grade fragment. Only an explicit local-only setup
     (TANDEM_FILE_EGRESS=local, for a model that runs on this Mac) may show the unmasked snippet, and still never for sensitive hits.
  5. Nothing is sent anywhere by this module: no network calls; the optional embedding rerank is local (hashing embedder by default).
"""
import os, re, io, json, math, zlib, sqlite3, shutil, subprocess, sys, time, zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import safety

SNIPPET_MAX = 160
BODY_MAX = 60_000
TEXT_EXT = {".txt", ".md", ".csv", ".json", ".log", ".rtf", ".html", ".xml", ".yaml", ".yml", ".py", ".swift", ".rs", ".js", ".ts", ".tex", ".org"}
IMAGE_EXT = {".png", ".jpg", ".jpeg", ".heic", ".tiff", ".tif", ".gif", ".bmp", ".webp"}
SKIP_DIRS = {"node_modules", ".git", "target", "__pycache__", ".build", "Library"}
MAX_BYTES = 40 * 1024 * 1024

# ----------------------------------------------------------------------------- sensitivity
SENSITIVE = [
    ("passport", r"\bpassport\b"),
    ("identity document", r"driver'?s?\s+licen[cs]e|national\s+id|identity\s+card|\bid\s+card\b|residence\s+permit|\bvisa\s+(?:no|number)\b"),
    ("social security number", r"\bssn\b|social\s+security|\b\d{3}-\d{2}-\d{4}\b"),
    ("tax", r"\btax(?:es)?\b|\b1040\b|\bw-?2\b|\bw-?9\b|\b1099\b|\bitr\b|\bhmrc\b|\birs\b"),
    ("medical", r"\bmedical\b|\bdiagnos\w+|\bprescription\b|\bpatient\b|lab\s+results?|health\s+record|\binsurance\s+claim\b|\bmedication\b"),
    ("key or secret", r"BEGIN (?:RSA |OPENSSH |EC |DSA |PGP )?PRIVATE KEY|\bAKIA[0-9A-Z]{16}\b|\bsk-[A-Za-z0-9_-]{20,}|api[_-]?key|secret[_ ]key|seed\s+phrase|recovery\s+phrase|\bpassword\b|\bpasswd\b"),
    ("bank or card", r"\bIBAN\b|account\s+number|routing\s+number|\bcard\s+number\b|\b(?:\d[ -]?){15}\d\b"),
]
_SENS = [(c, re.compile(p, re.I)) for c, p in SENSITIVE]


def sensitive_category(name, text):
    hay = f"{name}\n{text}"
    for cat, rx in _SENS:
        if rx.search(hay): return cat
    return ""


def mask(s):
    """Masks anything identifier-shaped: digit runs, emails, long mixed alphanumerics."""
    s = re.sub(r"[\w.+-]+@[\w-]+\.[\w.-]+", "•••@•••", s)
    s = re.sub(r"\d[\d\s().-]{2,}\d|\d", lambda m: "•" * min(len(m.group(0)), 4), s)
    s = re.sub(r"\b(?=\w*\d)(?=\w*[A-Za-z])\w{6,}\b", "•••", s)
    s = re.sub(r"\b[A-Za-z0-9+/_-]{24,}\b", "•••", s)
    return re.sub(r"\s+", " ", s).strip()


# ----------------------------------------------------------------------------- extraction
def _pdf_text(data):
    try:
        import pypdf
        r = pypdf.PdfReader(io.BytesIO(data))
        return "\n".join((p.extract_text() or "") for p in r.pages[:60])
    except ImportError:
        pass
    except Exception:
        return ""
    chunks = []
    for m in re.finditer(rb"stream\r?\n(.*?)\r?\nendstream", data, re.S):
        raw = m.group(1)
        try: raw = zlib.decompress(raw)
        except Exception: pass
        for t in re.finditer(rb"\((.*?)(?<!\\)\)\s*Tj|\[(.*?)\]\s*TJ", raw, re.S):
            if t.group(1) is not None: chunks.append(t.group(1))
            else: chunks += re.findall(rb"\((.*?)(?<!\\)\)", t.group(2))
    txt = b" ".join(chunks).decode("latin-1", "ignore")
    return re.sub(r"\\([()\\])", r"\1", txt)


def _docx_text(data):
    try:
        with zipfile.ZipFile(io.BytesIO(data)) as z:
            x = z.read("word/document.xml").decode("utf8", "ignore")
        return re.sub(r"<[^>]+>", " ", x)
    except Exception:
        return ""


def default_ocr(path):
    """OCR chain: ocrmac (Apple Vision), tesseract, then the app's own `Tandem --ocr` (Vision). '' when none is available."""
    try:
        from ocrmac import ocrmac
        return " ".join(t[0] for t in ocrmac.OCR(str(path)).recognize())
    except Exception:
        pass
    if shutil.which("tesseract"):
        r = subprocess.run(["tesseract", str(path), "-", "--psm", "3"], capture_output=True, text=True, timeout=60)
        if r.returncode == 0: return r.stdout
    tb = os.environ.get("TANDEM_OCR_BIN")
    if tb and Path(tb).exists():
        r = subprocess.run([tb, "--ocr", str(path)], capture_output=True, text=True, timeout=60)
        if r.returncode == 0: return r.stdout
    return ""


def extract(path, ocr=None):
    """-> (kind, text)"""
    ext = path.suffix.lower()
    if ext in IMAGE_EXT:
        try: return "image", (ocr or default_ocr)(path) or ""
        except Exception: return "image", ""
    if ext == ".pdf":
        return "pdf", _pdf_text(path.read_bytes())
    if ext == ".docx":
        return "document", _docx_text(path.read_bytes())
    if ext in TEXT_EXT:
        return "text", path.read_bytes()[:400_000].decode("utf8", "ignore")
    return "file", ""


# ----------------------------------------------------------------------------- embeddings (optional rerank)
class HashEmbedder:
    """Dependency-free small embedder: feature-hashed word and character-trigram counts. Local, deterministic, ~free. A real
    sentence model (the 0.6B trunk behind tools/route_server.py, or any tiny encoder) can replace it: anything with embed(text)->list[float]."""
    DIM = 256

    def embed(self, text):
        v = [0.0] * self.DIM
        t = re.sub(r"[^a-z0-9 ]", " ", text.lower())
        for w in t.split():
            v[hash(("w", w)) % self.DIM] += 1.0
            w2 = f" {w} "
            for i in range(len(w2) - 2): v[hash(("c", w2[i:i + 3])) % self.DIM] += 0.3
        n = math.sqrt(sum(x * x for x in v)) or 1.0
        return [x / n for x in v]


def _cos(a, b): return sum(x * y for x, y in zip(a, b))


# ----------------------------------------------------------------------------- the index
STOP = set("a an the of my me i is are was where what which find show get look for to in on at and or with about that this file files document documents scan scanned picture photo please can you do have did".split())


def _fts_query(q):
    words = [w for w in re.findall(r"[A-Za-z0-9]+", q.lower()) if w not in STOP and len(w) > 1]
    return " OR ".join(f'"{w}"*' for w in words), words


class FileIndex:
    def __init__(self, db_path=None, roots_path=None, ocr=None, embedder=None):
        base = safety.support_dir() / "file_index"
        base.mkdir(parents=True, exist_ok=True)
        self.db_path = Path(db_path) if db_path else base / "index.db"
        self.roots_path = Path(roots_path) if roots_path else base / "roots.json"
        self.ocr, self.embedder = ocr, embedder
        self.db = sqlite3.connect(str(self.db_path), check_same_thread=False)
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.executescript("""
            CREATE TABLE IF NOT EXISTS files(id INTEGER PRIMARY KEY, path TEXT UNIQUE, root TEXT, name TEXT, kind TEXT, size INTEGER, mtime REAL, sensitive TEXT);
            CREATE VIRTUAL TABLE IF NOT EXISTS fts USING fts5(name, body, tokenize='porter unicode61');""")

    # -- roots (user-chosen folders only)
    def roots(self):
        try: return [r for r in json.loads(self.roots_path.read_text()) if isinstance(r, str)]
        except Exception: return []

    def add_root(self, folder):
        p = str(Path(folder).expanduser().resolve())
        if not Path(p).is_dir(): raise ValueError("Not a folder: " + p)
        rs = self.roots()
        if p not in rs: rs.append(p); self.roots_path.write_text(json.dumps(rs))
        return p

    def remove_root(self, folder):
        p = str(Path(folder).expanduser().resolve())
        self.roots_path.write_text(json.dumps([r for r in self.roots() if r != p]))
        for (i,) in self.db.execute("SELECT id FROM files WHERE root=?", (p,)).fetchall(): self.db.execute("DELETE FROM fts WHERE rowid=?", (i,))
        self.db.execute("DELETE FROM files WHERE root=?", (p,)); self.db.commit()

    # -- indexing
    def index(self, folder=None):
        roots = [str(Path(folder).expanduser().resolve())] if folder else self.roots()
        allowed = set(self.roots())
        stats = {"added": 0, "updated": 0, "unchanged": 0, "removed": 0, "skipped": 0}
        for root in roots:
            if root not in allowed: raise PermissionError("That folder is not one you chose to index.")
            seen = set()
            for dp, dns, fns in os.walk(root, followlinks=False):
                dns[:] = [d for d in dns if not d.startswith(".") and d not in SKIP_DIRS]
                for fn in fns:
                    if fn.startswith("."): continue
                    p = Path(dp) / fn
                    try:
                        if p.is_symlink() or not p.is_file(): stats["skipped"] += 1; continue
                        st = p.stat()
                    except OSError: stats["skipped"] += 1; continue
                    seen.add(str(p))
                    row = self.db.execute("SELECT id, size, mtime FROM files WHERE path=?", (str(p),)).fetchone()
                    if row and row[1] == st.st_size and abs(row[2] - st.st_mtime) < 1e-6: stats["unchanged"] += 1; continue
                    kind, text = ("file", "") if st.st_size > MAX_BYTES else extract(p, self.ocr)
                    text = re.sub(r"\s+", " ", text)[:BODY_MAX]
                    sens = sensitive_category(p.name, text)
                    if row:
                        self.db.execute("DELETE FROM fts WHERE rowid=?", (row[0],)); self.db.execute("DELETE FROM files WHERE id=?", (row[0],)); stats["updated"] += 1
                    else: stats["added"] += 1
                    cur = self.db.execute("INSERT INTO files(path, root, name, kind, size, mtime, sensitive) VALUES(?,?,?,?,?,?,?)",
                                          (str(p), root, p.name, kind, st.st_size, st.st_mtime, sens))
                    self.db.execute("INSERT INTO fts(rowid, name, body) VALUES(?,?,?)", (cur.lastrowid, re.sub(r"[_\-.]+", " ", p.stem), text))
            for i, pth in self.db.execute("SELECT id, path FROM files WHERE root=?", (root,)).fetchall():
                if pth not in seen:
                    self.db.execute("DELETE FROM fts WHERE rowid=?", (i,)); self.db.execute("DELETE FROM files WHERE id=?", (i,)); stats["removed"] += 1
        self.db.commit()
        return stats

    # -- query
    def find(self, query, limit=5, egress=None, rerank=None):
        egress = egress or os.environ.get("TANDEM_FILE_EGRESS", "cloud")
        match, words = _fts_query(query)
        if not match: return []
        roots = tuple(self.roots())
        if not roots: return []
        marks = ",".join("?" * len(roots))
        rows = self.db.execute(
            f"SELECT f.path, f.kind, f.name, f.sensitive, bm25(fts, 3.0, 1.0) AS s, snippet(fts, 1, '', '', ' … ', 18), substr(fts.body, 1, 400) "
            f"FROM fts JOIN files f ON f.id = fts.rowid WHERE fts MATCH ? AND f.root IN ({marks}) ORDER BY s LIMIT 25", (match, *roots)).fetchall()
        use_rerank = self.embedder is not None if rerank is None else (rerank and self.embedder is not None)
        qv = self.embedder.embed(query) if use_rerank else None
        out = []
        for path, kind, name, sens, s, snip, head in rows:
            conf = (-s) / ((-s) + 2.0) if s < 0 else 0.05
            if any(w in name.lower() for w in words): conf = min(0.99, conf + 0.1)
            if qv is not None: conf = 0.6 * conf + 0.4 * max(0.0, _cos(qv, self.embedder.embed(name + " " + head)))
            out.append((conf, path, kind, name, sens, snip))
        out.sort(key=lambda r: -r[0])
        res = []
        for conf, path, kind, name, sens, snip in out[:max(1, min(limit, 10))]:
            if sens:
                snippet = f"[redacted: looks like a {sens} document; contents withheld]"
            else:
                s = (snip or name).strip()
                snippet = (mask(s) if egress != "local" else re.sub(r"\s+", " ", s))[:SNIPPET_MAX]
            res.append({"path": path, "kind": kind, "snippet": snippet, "confidence": round(min(conf, 0.99), 2),
                        **({"sensitive": sens} if sens else {})})
        return res


def format_results(rs):
    if not rs: return "No matching file in the folders you chose."
    lines = []
    for r in rs:
        lines.append(f"- {r['path']}  [{r['kind']}{', sensitive: ' + r['sensitive'] if r.get('sensitive') else ''}]  confidence {r['confidence']}\n    {r['snippet']}")
    return "\n".join(lines) + "\n(These are locations and fragments only. Sensitive files are never read out; tell the user where the file is.)"


def register(mcp, index=None, gate=None):
    """Adds find_file (read) and index_folder (write: the user is choosing a folder to be read)."""
    g = gate or safety.Gate()
    state = {"i": index}

    def I():
        if state["i"] is None:
            emb = HashEmbedder() if os.environ.get("TANDEM_FILE_RERANK") == "1" else None
            state["i"] = FileIndex(embedder=emb)
        return state["i"]

    @mcp.tool()
    def find_file(query: str, limit: int = 5) -> str:
        """Find a file on this Mac by what it is about, not its name ('my passport scan', 'the lease'). Searches only the folders the
        user chose to index. Returns path, kind, a short snippet and a confidence, never full contents. Sensitive files (ID, tax,
        medical, keys) return only their location. Tell the user where it is; do not claim to have read it."""
        return g.run("find_file", safety.READ, dict(query=query, limit=limit), None, lambda **k: format_results(I().find(**k)))

    @safety.guarded_tool(mcp, g, safety.WRITE, lambda folder: f"Index the folder {folder} so I can find files in it? Its file names and text will be stored on this Mac only.")
    def index_folder(folder: str) -> str:
        """Add a folder the user chose to the private file index and scan it now."""
        i = I(); p = i.add_root(folder); st = i.index(p)
        return f"Indexed {p}: {st['added']} new, {st['updated']} changed, {st['unchanged']} unchanged."

    return ["find_file", "index_folder"]
