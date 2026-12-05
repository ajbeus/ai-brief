"""AI Brief: collect AI headlines, rank them for free, write a Rainmeter include file.

Usage:
    python fetch_news.py            # normal run (ranker from config.json)
    python fetch_news.py --check    # verify every enabled source in sources.json and exit
    python fetch_news.py --ranker heuristic|ollama|claude   # override config.json for one run

Rankers (config.json "ranker"):
    heuristic  default. Weighted score: HN points/comments (log), number of distinct sources covering
               the story, source weight, keyword bonus, recency decay. No network calls beyond the feeds.
    ollama     heuristic picks the stories; a local Ollama model only rewrites the "why it matters" lines.
               Falls back silently to the heuristic summary when Ollama isn't reachable.
    claude     stub, not implemented (no paid APIs). Falls back to heuristic.

Environment:
    AIBRIEF_SKIN_DIR   override the Rainmeter skin folder (default: <Rainmeter SkinPath>\\AIBrief)
"""
from __future__ import annotations

import argparse
import calendar
import ctypes
import difflib
import html
import json
import logging
import math
import os
import re
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from logging.handlers import RotatingFileHandler
from pathlib import Path
from urllib.parse import urlsplit, urlunsplit, parse_qsl, urlencode, quote

import feedparser
import requests

BASE_DIR = Path(__file__).resolve().parent
SOURCES_FILE = BASE_DIR / "sources.json"
CONFIG_FILE = BASE_DIR / "config.json"
CONFIG_EXAMPLE = BASE_DIR / "config.example.json"
HISTORY_DIR = BASE_DIR / "brief_history"
LOG_FILE = BASE_DIR / "fetch_news.log"
USER_AGENT = "windows:aibrief-widget:v1.1 (personal RSS reader)"
HTTP_TIMEOUT = 20

DEFAULT_CONFIG = {
    "user_name": "", "ranker": "heuristic", "top_n": 6, "lookback_hours": 36, "max_per_source": 2,
    "weekly": {"enabled": True, "lookback_days": 7, "top_n": 6, "max_per_source": 2, "w_recency": 2.0,
               "history_candidates": 30},
    "heuristic": {"w_points": 1.5, "w_comments": 0.8, "w_coverage": 4.0, "w_source": 1.0, "w_keyword": 2.0,
                  "keyword_cap": 3, "w_recency": 6.0,
                  "keywords": ["release", "launch", "model", "safety", "benchmark", "open-source", "regulation", "funding"]},
    "ollama": {"url": "http://localhost:11434", "model": "llama3.2:3b", "top_k": 15, "timeout_seconds": 90},
}

log = logging.getLogger("aibrief")


# --------------------------------------------------------------------------- setup
def setup_logging() -> None:
    log.setLevel(logging.INFO)
    fmt = logging.Formatter("%(asctime)s %(levelname)s %(message)s")
    fh = RotatingFileHandler(LOG_FILE, maxBytes=1_000_000, backupCount=3, encoding="utf-8")
    fh.setFormatter(fmt)
    log.addHandler(fh)
    if sys.stdout is not None:  # pythonw has no console
        try:
            sys.stdout.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass
        sh = logging.StreamHandler(sys.stdout)
        sh.setFormatter(fmt)
        log.addHandler(sh)


def load_config() -> dict:
    cfg = json.loads(json.dumps(DEFAULT_CONFIG))
    path = CONFIG_FILE if CONFIG_FILE.exists() else CONFIG_EXAMPLE  # config.json is personal + gitignored
    if path.exists():
        user = json.loads(path.read_text(encoding="utf-8-sig"))
        for k, v in user.items():
            if isinstance(v, dict) and isinstance(cfg.get(k), dict):
                cfg[k].update(v)
            else:
                cfg[k] = v
    return cfg


def documents_dir() -> Path:
    """Real Documents folder (respects OneDrive redirection)."""
    try:
        buf = ctypes.create_unicode_buffer(260)
        if ctypes.windll.shell32.SHGetFolderPathW(None, 5, None, 0, buf) == 0 and buf.value:  # CSIDL_PERSONAL
            return Path(buf.value)
    except Exception:
        pass
    return Path(os.environ.get("USERPROFILE", str(Path.home()))) / "Documents"


def read_text_any(path: Path) -> str:
    raw = path.read_bytes()
    if raw.startswith(b"\xff\xfe") or raw.startswith(b"\xfe\xff"):
        return raw.decode("utf-16")
    return raw.decode("utf-8-sig", errors="replace")


def rainmeter_skins_dir() -> Path:
    ini = Path(os.environ.get("APPDATA", "")) / "Rainmeter" / "Rainmeter.ini"
    if ini.exists():
        m = re.search(r"^\s*SkinPath\s*=\s*(.+?)\s*$", read_text_any(ini), re.M | re.I)
        if m:
            return Path(os.path.expandvars(m.group(1)))
    return documents_dir() / "Rainmeter" / "Skins"


def skin_dir(cfg: dict | None = None) -> Path:
    """Installed AIBrief skin folder. Order: AIBRIEF_SKIN_DIR env var, then config.json "skins_dir"
    (written by setup.ps1 after it resolves where Rainmeter's skins actually live), then a best guess."""
    override = os.environ.get("AIBRIEF_SKIN_DIR")
    if override:
        return Path(override)
    configured = str((cfg or load_config()).get("skins_dir") or "").strip()
    if configured:
        return Path(os.path.expandvars(configured)) / "AIBrief"
    return rainmeter_skins_dir() / "AIBrief"


# --------------------------------------------------------------------------- text helpers
TAG_RE = re.compile(r"<[^>]+>")
WS_RE = re.compile(r"\s+")
EMOJI_RE = re.compile("[\U0001F000-\U0001FAFF\u2600-\u27BF\uFE0F\u200D]")


def clean_text(s: str | None) -> str:
    if not s:
        return ""
    s = html.unescape(TAG_RE.sub(" ", s))
    return WS_RE.sub(" ", s).strip()


def truncate(s: str, n: int) -> str:
    s = s.strip()
    if len(s) <= n:
        return s
    cut = s[: n - 1].rsplit(" ", 1)[0]
    if len(cut) < n * 0.6:
        cut = s[: n - 1]
    return cut.rstrip(" ,;:-") + "\u2026"


SENT_SPLIT = re.compile(r"(?<=[.!?])[\"'\u201d\u2019)]?\s+(?=[A-Z0-9\"'\u201c\u2018(])")
ABBREV_END = re.compile(r"\b(?:U\.S|U\.K|E\.U|Inc|Corp|Ltd|Mr|Ms|Dr|St|vs|e\.g|i\.e|No)\.$")


def first_sentence(text: str, title: str = "") -> str:
    """First sentence of a description, skipping boilerplate and sentences that just repeat the title."""
    text = clean_text(text)
    text = re.sub(r"^arXiv:\S+\s+Announce Type:\s*\S+\s+Abstract:\s*", "", text)
    text = re.sub(r"^(The post .*? appeared first on .*?\.)$", "", text)
    parts, buf = [], ""
    for piece in SENT_SPLIT.split(text):
        buf = f"{buf} {piece}".strip() if buf else piece
        if not ABBREV_END.search(buf):
            parts.append(buf)
            buf = ""
    if buf:
        parts.append(buf)
    tkey = title_key(title)
    for p in parts:
        pk = title_key(p)
        if len(pk) < 25:
            continue
        if tkey and (pk.startswith(tkey[:40]) or difflib.SequenceMatcher(None, pk, tkey).ratio() > 0.8):
            continue
        return truncate(p, 100)
    return ""


TRACKING_PARAMS = {"utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content", "ref", "ref_src", "fbclid", "gclid"}


def normalize_url(url: str) -> str:
    try:
        p = urlsplit(url.strip())
        q = [(k, v) for k, v in parse_qsl(p.query) if k.lower() not in TRACKING_PARAMS]
        host = p.netloc.lower().removeprefix("www.")
        path = p.path.rstrip("/")
        if "arxiv.org" in host or host == "huggingface.co" and path.startswith("/papers/"):
            m = re.search(r"(\d{4}\.\d{4,5})", path)  # arXiv id: abs/pdf/HF papers collapse together
            if m:
                return "arxiv:" + m.group(1)
        return urlunsplit(("https", host, path, urlencode(q), ""))
    except Exception:
        return url.strip().lower()


STOPWORDS = set("the a an and or of to in on for with from by at as is are was were be its it this that new how why what who after over into says said will can about more than their your our".split())


def title_key(t: str) -> str:
    return WS_RE.sub(" ", re.sub(r"[^a-z0-9 ]+", " ", t.lower())).strip()


def title_words(t: str) -> set[str]:
    return {w for w in title_key(t).split() if len(w) > 2 and w not in STOPWORDS}


def entry_time(e) -> float | None:
    for attr in ("published_parsed", "updated_parsed", "created_parsed"):
        st = e.get(attr)
        if st:
            return float(calendar.timegm(st))
    return None


AI_RE = re.compile(r"\b(AI|A\.I\.|AGI|LLMs?|Claude|GPT[-\w]*|ChatGPT|Gemini|OpenAI|Anthropic|DeepMind|Llama|Mistral|Copilot|"
                   r"chatbots?|neural|machine learning|deep learning|models?|agents?|Nvidia|xAI|Grok|Qwen|DeepSeek|inference)\b", re.I)


# --------------------------------------------------------------------------- fetchers
def http_get(url: str, **kw) -> requests.Response:
    r = requests.get(url, headers={"User-Agent": USER_AGENT}, timeout=HTTP_TIMEOUT, **kw)
    r.raise_for_status()
    return r


def new_item(title, url, src, desc, ts, points=0, comments=0) -> dict:
    return {"title": title, "url": url, "source": src["name"], "desc": desc or "", "published": ts,
            "points": int(points or 0), "comments": int(comments or 0), "weight": float(src.get("weight", 3))}


def fetch_rss(src: dict, cutoff: float) -> list[dict]:
    r = http_get(src["url"])
    feed = feedparser.parse(r.content)
    if not feed.entries and feed.bozo:
        raise ValueError(f"unparseable feed: {feed.bozo_exception}")
    items = []
    for e in feed.entries:
        ts = entry_time(e)
        if ts is None or ts < cutoff:
            continue
        title = EMOJI_RE.sub("", clean_text(e.get("title"))).strip(" ,")
        link = e.get("link") or ""
        if not title or not link:
            continue
        raw_desc = e.get("summary") or e.get("description") or ""
        if "arxiv" in src["url"]:
            if str(e.get("arxiv_announce_type", "new")).startswith("replace"):
                continue
            title = re.sub(r"\s*\(arXiv:[^)]*\)\s*$", "", title)
        if "techmeme.com" in src["url"]:
            # Techmeme links to its own permalink; the first non-Techmeme link is the original story
            # (skipping blocked sites, e.g. an author's x.com profile placed before the article link)
            for href in re.findall(r'href="(https?://[^"]+)"', raw_desc):
                href = html.unescape(href)
                if url_host(href) != "techmeme.com" and not is_blocked(href):
                    link = href
                    break
            # description is "[Author / Outlet:] Headline — article lead"; keep only the lead
            d = clean_text(raw_desc)
            raw_desc = d.split(" — ", 1)[1] if " — " in d else ""
        if src.get("ai_filter") and not AI_RE.search(f"{title} {clean_text(raw_desc)[:400]}"):
            continue
        items.append(new_item(title, link, src, clean_text(raw_desc)[:600], ts))
    items.sort(key=lambda x: x["published"], reverse=True)
    return items[: src.get("limit", 25)]


def fetch_hn(src: dict, cutoff: float) -> list[dict]:
    since = int(time.time() - src.get("hours", 24) * 3600)
    terms = [t.strip() for t in re.split(r"\bOR\b", src.get("query", "AI"), flags=re.I) if t.strip()]
    hits: dict[str, dict] = {}
    for term in terms:  # Algolia has no boolean OR in plain queries, so one request per term
        r = http_get("https://hn.algolia.com/api/v1/search", params={
            "query": term, "tags": "story", "hitsPerPage": 50, "numericFilters": f"created_at_i>{since}"})
        for h in r.json().get("hits", []):
            hits[h["objectID"]] = h
    items = []
    for h in hits.values():
        title = clean_text(h.get("title"))
        if not title or not AI_RE.search(title):  # Algolia matches loosely; require an AI word in the title
            continue
        if not h.get("url"):  # Ask HN / text posts: user-generated, no original article to link to
            continue
        hn_link = f"https://news.ycombinator.com/item?id={h['objectID']}"
        it = new_item(title, h["url"], src, clean_text(h.get("story_text"))[:600],
                      float(h.get("created_at_i", time.time())), h.get("points"), h.get("num_comments"))
        it["hn_url"] = hn_link
        items.append(it)
    items.sort(key=lambda x: x["points"], reverse=True)
    return items[: src.get("limit", 30)]


def fetch_hf_papers(src: dict, cutoff: float) -> list[dict]:
    days = int(src.get("days", 1))
    if days <= 1:
        data = http_get(src["url"]).json()
    else:  # weekly: the API returns one day at a time
        data, base = [], src["url"].split("?")[0]
        for d in range(days):
            day = datetime.fromtimestamp(time.time() - d * 86400).strftime("%Y-%m-%d")
            try:
                data += http_get(base, params={"date": day, "limit": 100}).json()
            except Exception as ex:
                log.info("HF papers %s: %s", day, ex)
    items = []
    for d in data:
        p = d.get("paper", {})
        stamp = p.get("submittedOnDailyAt") or d.get("publishedAt")
        try:
            ts = datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp()
        except Exception:
            continue
        if ts < cutoff or not p.get("id"):
            continue
        items.append(new_item(clean_text(d.get("title") or p.get("title")), f"https://huggingface.co/papers/{p['id']}",
                              src, clean_text(p.get("summary") or d.get("summary"))[:600], ts,
                              p.get("upvotes", 0), d.get("numComments", 0)))
    items.sort(key=lambda x: x["points"], reverse=True)  # rank by upvotes
    return items[: src.get("limit", 10)]


FETCHERS = {"rss": fetch_rss, "hn_algolia": fetch_hn, "hf_papers": fetch_hf_papers}


BLOCKED_DOMAINS: set[str] = set()   # filled from sources.json "blocked_domains"
AGGREGATORS: dict[str, str] = {}     # source name -> short label, for sources that link to other sites


def load_sources() -> list[dict]:
    cfg = json.loads(SOURCES_FILE.read_text(encoding="utf-8-sig"))
    BLOCKED_DOMAINS.clear()
    BLOCKED_DOMAINS.update(d.strip().lower().removeprefix("www.") for d in cfg.get("blocked_domains", []) if d.strip())
    AGGREGATORS.clear()
    AGGREGATORS.update({s["name"]: s.get("short_name", s["name"]) for s in cfg["sources"] if s.get("aggregator")})
    return [s for s in cfg["sources"] if s.get("enabled", True)]


def url_host(url: str) -> str:
    try:
        return (urlsplit(url).hostname or "").lower().removeprefix("www.")
    except Exception:
        return ""


def is_blocked(url: str) -> bool:
    """True if the link points at a blocked domain or any of its subdomains (old.reddit.com, mobile.x.com...)."""
    host = url_host(url)
    return any(host == d or host.endswith("." + d) for d in BLOCKED_DOMAINS)


def drop_blocked(items: list[dict], where: str) -> list[dict]:
    kept = [it for it in items if not is_blocked(it["url"])]
    for it in items:
        if is_blocked(it["url"]):
            log.info("blocked (%s): %s | %s", where, it["source"], it["url"])
    return kept


def collect(sources: list[dict], hours: float) -> tuple[list[dict], dict]:
    cutoff = time.time() - hours * 3600
    status: dict[str, str] = {}

    def run(src):
        try:
            return src["name"], FETCHERS[src["type"]](src, cutoff), None
        except Exception as ex:  # a dead source must never kill the run
            return src["name"], [], f"{type(ex).__name__}: {ex}"

    all_items: list[dict] = []
    with ThreadPoolExecutor(max_workers=8) as pool:
        for name, items, err in pool.map(run, sources):
            if err:
                status[name] = "ERROR " + err[:200]
                log.warning("source %s failed: %s", name, err)
            else:
                kept = drop_blocked(items, name)
                status[name] = f"ok ({len(kept)} items" + (f", {len(items) - len(kept)} blocked)" if len(kept) < len(items) else ")")
                log.info("source %s: %d items (%d blocked)", name, len(kept), len(items) - len(kept))
                items = kept
            all_items.extend(items)
    return all_items, status


# --------------------------------------------------------------------------- clustering
def same_story(a: dict, b: dict) -> bool:
    if a["_url"] == b["_url"]:
        return True
    ka, kb = a["_tkey"], b["_tkey"]
    if ka == kb or difflib.SequenceMatcher(None, ka, kb).ratio() >= 0.85:
        return True
    wa, wb = a["_words"], b["_words"]
    if len(wa) >= 4 and len(wb) >= 4:
        shared = len(wa & wb)
        return shared >= 4 and shared / len(wa | wb) >= 0.5
    return False


def cluster(items: list[dict]) -> list[dict]:
    """Group items about the same story (same URL or near-identical title). Returns one dict per story."""
    for it in items:
        it["_url"], it["_tkey"], it["_words"] = normalize_url(it["url"]), title_key(it["title"]), title_words(it["title"])
    parent = list(range(len(items)))

    def find(i):
        while parent[i] != i:
            parent[i] = parent[parent[i]]
            i = parent[i]
        return i

    for i in range(len(items)):
        for j in range(i + 1, len(items)):
            if find(i) != find(j) and same_story(items[i], items[j]):
                parent[find(j)] = find(i)
    groups: dict[int, list[dict]] = {}
    for i, it in enumerate(items):
        groups.setdefault(find(i), []).append(it)

    stories = []
    for members in groups.values():
        # Primary item: highest-weight source, preferring non-HN (HN just links to the original)
        lead = max(members, key=lambda m: (m["weight"], m["source"] != "Hacker News", len(m["desc"])))
        stories.append({
            "title": lead["title"], "url": lead["url"], "source": lead["source"], "label": display_label(lead),
            "sources": sorted({m["source"] for m in members}),
            "points": max(m["points"] for m in members), "comments": max(m["comments"] for m in members),
            "weight": max(m["weight"] for m in members), "published": max(m["published"] for m in members),
            "descs": [m["desc"] for m in sorted(members, key=lambda m: -m["weight"]) if m["desc"]],
            "hn": next((m for m in members if m["source"] == "Hacker News"), None),
        })
    return stories


def display_label(it: dict) -> str:
    """Name shown on the widget. Aggregators (HN, Techmeme...) link elsewhere, so name the site actually linked."""
    short = AGGREGATORS.get(it["source"])
    host = url_host(it["url"])
    if short is None or not host:
        return it["source"]
    return f"{host} via {short}"


# --------------------------------------------------------------------------- ranking
def heuristic_score(s: dict, cfg: dict, hours: float, now: float) -> tuple[float, dict]:
    h = cfg["heuristic"]
    text = f"{s['title']} {s['descs'][0] if s['descs'] else ''}".lower()
    kw_hits = sum(1 for k in h["keywords"] if re.search(r"\b" + re.escape(k.lower()) + r"\b", text))
    age_h = max(0.0, (now - s["published"]) / 3600)
    parts = {
        "points": h["w_points"] * math.log1p(s["points"]),
        "comments": h["w_comments"] * math.log1p(s["comments"]),
        "coverage": h["w_coverage"] * (len(s["sources"]) - 1),
        "source": h["w_source"] * s["weight"],
        "keyword": h["w_keyword"] * min(kw_hits, h["keyword_cap"]),
        "recency": h["w_recency"] * max(0.0, 1 - age_h / hours),
    }
    return sum(parts.values()), {k: round(v, 2) for k, v in parts.items()}


def summary_line(s: dict) -> str:
    for d in s["descs"]:
        line = first_sentence(d, s["title"])
        if line:
            return line
    if s["hn"]:
        return f"{s['points']} points and {s['comments']} comments on Hacker News"
    others = [x for x in s["sources"] if x != s["source"]]
    return truncate(f"Also covered by {', '.join(others)}", 100) if others else f"New from {s.get('label') or s['source']}"


def rank_heuristic(stories: list[dict], cfg: dict, hours: float) -> list[dict]:
    now = time.time()
    for s in stories:
        s["score"], s["score_parts"] = heuristic_score(s, cfg, hours, now)
        s["why"] = summary_line(s)
    return sorted(stories, key=lambda s: s["score"], reverse=True)


def pick_top(ranked: list[dict], cfg: dict) -> list[dict]:
    picks, per_source = [], {}
    for s in ranked:
        if per_source.get(s["source"], 0) >= cfg["max_per_source"]:
            continue
        per_source[s["source"]] = per_source.get(s["source"], 0) + 1
        picks.append(s)
        if len(picks) == cfg["top_n"]:
            break
    return picks


def ollama_rewrite(cands: list[dict], cfg: dict) -> int:
    """Rewrite 'why' lines in place with a local model. Never changes which stories are picked.
    Returns how many lines were rewritten; returns 0 silently if Ollama is unavailable."""
    o = cfg["ollama"]
    base = o["url"].rstrip("/")
    try:
        requests.get(f"{base}/api/tags", timeout=2).raise_for_status()
    except Exception:
        log.info("Ollama not reachable at %s; keeping heuristic summaries", base)
        return 0
    listing = "\n".join(f"{i}. {c['title']} ({c['source']}). Context: {truncate((c['descs'] or [''])[0], 300)}"
                        for i, c in enumerate(cands))
    prompt = ("For each AI news story below, write one plain sentence (under 100 characters) saying why it matters "
              "to someone following AI. No hype, no emoji, do not repeat the headline.\n"
              'Reply with JSON only: {"items": [{"n": <number>, "why": "<sentence>"}]}\n\n' + listing)
    try:
        r = requests.post(f"{base}/api/generate", timeout=o["timeout_seconds"], json={
            "model": o["model"], "prompt": prompt, "stream": False, "format": "json",
            "options": {"temperature": 0.2}})
        r.raise_for_status()
        data = json.loads(r.json().get("response", "{}"))
        rows = data.get("items", data if isinstance(data, list) else [])
    except Exception as ex:
        log.info("Ollama rewrite failed (%s); keeping heuristic summaries", type(ex).__name__)
        return 0
    done = 0
    for row in rows if isinstance(rows, list) else []:
        try:
            n, why = int(row["n"]), clean_text(str(row["why"]))
        except (KeyError, TypeError, ValueError):
            continue
        if 0 <= n < len(cands) and 15 <= len(why) and not why.lower().startswith(cands[n]["title"].lower()[:30]):
            cands[n]["why"] = truncate(why, 100)
            done += 1
    log.info("Ollama (%s) rewrote %d of %d summaries", o["model"], done, len(cands))
    return done


def rank_claude_stub(*_a, **_k):
    raise NotImplementedError("claude ranker is a placeholder; no paid APIs are used")


# --------------------------------------------------------------------------- output
def rm_text(s: str, limit: int) -> str:
    """Make a string safe as a Rainmeter variable value."""
    s = clean_text(s)
    s = s.replace("#", "\uff03").replace("%", "\uff05").replace("[", "(").replace("]", ")")
    s = s.replace('"', "\u201d").replace("`", "'")
    s = re.sub(r"[\x00-\x1f\x7f]", " ", s).strip()
    return truncate(s, limit)


def rm_url(u: str) -> str:
    u = u.strip().split("#", 1)[0]
    return quote(u, safe=":/?&=%@+,;~!$'()*-._")  # encodes spaces, quotes, brackets, non-ascii


def atomic_write(path: Path, text: str, encoding: str = "utf-8") -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=path.name, suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding=encoding, newline="\r\n") as f:
            f.write(text)
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def story_source_label(p: dict) -> str:
    n = len(p.get("sources", []))
    return (p.get("label") or p["source"]) + (f" +{n - 1}" if n > 1 else "")


def write_inc(picks: list[dict], label: str, path: Path, top_n: int = 6, prefix: str = "",
              extra: dict | None = None) -> None:
    """Write Rainmeter variables (Title1, Url1, ...). news.inc and weekly.inc use the same names;
    the skin picks which file to @Include via NewsFile in settings.inc."""
    now = datetime.now()
    lines = ["; Generated by fetch_news.py. Do not edit; overwritten on every run.", "[Variables]",
             f"{prefix}Updated=" + f"{now:%a %b} {now.day}, {now:%I:%M %p}".replace(" 0", " "),
             f"{prefix}HeaderDate={now:%A, %B} {now.day}",
             f"{prefix}RankedBy={label}",
             f"{prefix}Count={len(picks)}"]
    for k, v in (extra or {}).items():
        lines.append(f"{k}={v}")
    for i in range(1, max(top_n, 6) + 1):
        p = picks[i - 1] if i <= len(picks) else None
        lines += [f"{prefix}Title{i}={rm_text(p['title'], 120) if p else ''}",
                  f"{prefix}Url{i}={rm_url(p['url']) if p else ''}",
                  f"{prefix}Source{i}={rm_text(story_source_label(p), 40) if p else ''}",
                  f"{prefix}Why{i}={rm_text(p['why'], 100) if p else ''}",
                  f"{prefix}Empty{i}={0 if p else 1}"]
    # Rainmeter reads INI/@Include files through the Win32 profile API, which only decodes
    # non-ASCII text from UTF-16 LE (UTF-8 shows mojibake like "â€™"), so write UTF-16 with BOM.
    atomic_write(path, "\n".join(lines) + "\n", encoding="utf-16")


def notify_rainmeter() -> None:
    exe = Path(os.environ.get("ProgramFiles", r"C:\Program Files")) / "Rainmeter" / "Rainmeter.exe"
    try:
        running = "Rainmeter.exe" in subprocess.run(["tasklist", "/FI", "IMAGENAME eq Rainmeter.exe"],
                                                    capture_output=True, text=True, creationflags=0x08000000).stdout
        if exe.exists() and running:
            subprocess.run([str(exe), "!Refresh", "AIBrief"], timeout=15, creationflags=0x08000000)
    except Exception as ex:
        log.info("could not refresh Rainmeter skin: %s", ex)


# --------------------------------------------------------------------------- main
def check_sources(cfg: dict) -> int:
    _, status = collect(load_sources(), cfg["lookback_hours"])
    bad = 0
    for name, st in status.items():
        print(f"{'OK ' if st.startswith('ok') else 'BAD'} {name:20} {st}")
        bad += not st.startswith("ok")
    return 1 if bad else 0


def rank_and_pick(stories: list[dict], cfg: dict, ranker: str, hours: float) -> tuple[list[dict], list[dict], str]:
    if ranker == "claude":
        try:
            rank_claude_stub()
        except NotImplementedError as ex:
            log.warning("%s; using heuristic", ex)
    ranked = rank_heuristic(stories, cfg, hours)
    label = "heuristic ranking"
    if ranker == "ollama":
        if ollama_rewrite(ranked[: int(cfg["ollama"]["top_k"])], cfg):
            label = "heuristic + Ollama summaries"
    return pick_top(ranked, cfg), ranked, label


def history_candidates(days: int) -> list[dict]:
    """Candidate stories saved by earlier daily runs, expanded back to one item per covering source."""
    items, cutoff = [], time.time() - days * 86400
    for f in sorted(HISTORY_DIR.glob("????-??-??.json"))[-days - 1:]:
        try:
            data = json.loads(f.read_text(encoding="utf-8"))
        except Exception:
            continue
        for c in data.get("candidates", []):
            if c.get("published", 0) < cutoff:
                continue
            for src in c.get("sources") or [c["source"]]:
                items.append({"title": c["title"], "url": c["url"], "source": src, "desc": c.get("desc", ""),
                              "published": c["published"], "points": c.get("points", 0),
                              "comments": c.get("comments", 0), "weight": c.get("weight", 3)})
    return drop_blocked(items, "history")


def name_vars(cfg: dict) -> dict:
    name = rm_text(str(cfg.get("user_name") or "").strip(), 40)
    return {"UserName": name, "NameSuffix": f", {name}" if name else ""}


def run_weekly(cfg: dict, ranker: str, sources: list[dict], out_dir: Path) -> None:
    w = cfg["weekly"]
    days = int(w["lookback_days"])
    hours = days * 24.0
    wsources = []
    for src in sources:
        src = dict(src)
        if src["type"] == "hn_algolia":
            src.update(hours=hours, limit=max(src.get("limit", 30), 50))
        elif src["type"] == "hf_papers":
            src.update(days=days, limit=max(src.get("limit", 10), 20))
        elif "limit" in src:
            src["limit"] = src["limit"] * 2
        wsources.append(src)
    items, _ = collect(wsources, hours)
    hist = history_candidates(days)
    stories = cluster(items + hist)
    log.info("weekly: %d live + %d history items -> %d stories", len(items), len(hist), len(stories))
    if not stories:
        log.warning("weekly: nothing to rank; keeping existing weekly.inc")
        return
    wcfg = json.loads(json.dumps(cfg))
    wcfg["heuristic"]["w_recency"] = w["w_recency"]
    wcfg["top_n"], wcfg["max_per_source"] = w["top_n"], w["max_per_source"]
    picks, _, label = rank_and_pick(stories, wcfg, ranker, hours)
    write_inc(picks, label, out_dir / "weekly.inc", wcfg["top_n"], extra=name_vars(cfg))
    log.info("weekly: wrote %d stories (%s)", len(picks), label)
    for p in picks:
        log.info("  W %.1f %s | %s", p.get("score", 0), p["title"][:70], "/".join(p.get("sources", [])))
    atomic_write(HISTORY_DIR / f"week-{datetime.now():%Y-%m-%d}.json", json.dumps(
        {"date": datetime.now().isoformat(timespec="seconds"), "days": days, "label": label,
         "picks": [{k: p.get(k) for k in ("title", "url", "source", "label", "sources", "why", "score", "score_parts")}
                   for p in picks]}, indent=2, ensure_ascii=False))


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true", help="verify sources and exit")
    ap.add_argument("--ranker", choices=["heuristic", "ollama", "claude"], help="override config.json ranker")
    ap.add_argument("--mode", choices=["both", "daily", "weekly"], default="both",
                    help="which brief to build (default both; weekly only if enabled in config)")
    ap.add_argument("--set-name", metavar="NAME", help="save the greeting name in config.json and exit")
    ap.add_argument("--get-name", action="store_true", help="print the greeting name from config and exit")
    ap.add_argument("--set-skins-dir", metavar="PATH", help="save Rainmeter's Skins folder in config.json and exit")
    ap.add_argument("--get-skin-dir", action="store_true", help="print the AIBrief skin folder this script writes to")
    args = ap.parse_args()
    if args.get_name:
        print(load_config().get("user_name", ""))
        return 0
    if args.get_skin_dir:
        print(skin_dir())
        return 0
    if args.set_name is not None or args.set_skins_dir is not None:
        src = CONFIG_FILE if CONFIG_FILE.exists() else CONFIG_EXAMPLE
        data = json.loads(src.read_text(encoding="utf-8-sig"))
        if args.set_name is not None:
            data["user_name"] = args.set_name.strip()
        if args.set_skins_dir is not None:
            data["skins_dir"] = args.set_skins_dir.strip()
        atomic_write(CONFIG_FILE, json.dumps(data, indent=2, ensure_ascii=False) + "\n")
        return 0
    setup_logging()
    cfg = load_config()
    if args.check:
        return check_sources(cfg)

    ranker = args.ranker or cfg.get("ranker", "heuristic")
    hours = float(cfg["lookback_hours"])
    sources = load_sources()
    out_dir = skin_dir(cfg) / "@Resources"
    HISTORY_DIR.mkdir(exist_ok=True)
    log.info("=== run start (ranker=%s, mode=%s) ===", ranker, args.mode)
    rc = 0

    if args.mode in ("both", "daily"):
        items, status = collect(sources, hours)
        stories = cluster(items)
        log.info("%d items -> %d stories after clustering", len(items), len(stories))
        inc_path = out_dir / "news.inc"
        extra = name_vars(cfg)
        ranked: list[dict] = []
        if stories:
            picks, ranked, label = rank_and_pick(stories, cfg, ranker, hours)
        elif inc_path.exists():  # never blank the widget: keep the last brief
            log.warning("no stories at all; keeping existing news.inc")
            picks, label, rc = None, "", 1
        else:
            picks = [{"title": "No AI news fetched yet", "url": "https://news.ycombinator.com", "source": "AI Brief",
                      "sources": [], "why": "All sources failed; see fetch_news.log"}]
            label = "no data"
        if picks is not None:
            write_inc(picks, label, inc_path, cfg["top_n"], extra=extra)
            log.info("wrote %s (%d stories, %s)", inc_path, len(picks), label)
            for p in picks:
                log.info("  %.1f %s | %s | %s", p.get("score", 0), p["title"][:70], "/".join(p.get("sources", [])),
                         p.get("score_parts"))
            hist = {"date": datetime.now().isoformat(timespec="seconds"), "ranker": ranker, "label": label,
                    "sources": status, "stories_considered": len(stories),
                    "picks": [{k: p.get(k) for k in ("title", "url", "source", "label", "sources", "why", "score",
                                                     "score_parts", "points", "comments")} for p in picks],
                    # kept so the weekly brief can look back over the week
                    "candidates": [{"title": s_["title"], "url": s_["url"], "source": s_["source"],
                                    "sources": s_["sources"], "desc": (s_["descs"] or [""])[0][:400],
                                    "published": s_["published"], "points": s_["points"],
                                    "comments": s_["comments"], "weight": s_["weight"]}
                                   for s_ in ranked[: int(cfg["weekly"]["history_candidates"])]]}
            atomic_write(HISTORY_DIR / f"{datetime.now():%Y-%m-%d}.json", json.dumps(hist, indent=2, ensure_ascii=False))

    if args.mode in ("both", "weekly") and cfg["weekly"].get("enabled", True):
        try:
            run_weekly(cfg, ranker, sources, out_dir)
        except Exception:
            log.exception("weekly brief failed; daily brief unaffected")

    notify_rainmeter()
    log.info("=== run done ===")
    return rc


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception:
        log.exception("fatal error")
        sys.exit(2)
