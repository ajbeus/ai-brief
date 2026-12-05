# AI Brief

A Windows desktop widget (Rainmeter + Python) that greets you and shows the most important AI stories of the day,
or of the past week. Everything is free: no API keys and no paid services.

- Greets you by time of day ("Good morning, Sam").
- Shows the top 6 AI stories, pulled from about 20 sources (lab blogs, Techmeme, Hacker News, Hugging Face papers, newsletters, arXiv).
- Has a **Today / Week** toggle. Week shows the top stories of the last 7 days.
- Ranks stories with a transparent heuristic. Optionally, a local Ollama model can rewrite the "why it matters" lines.
- Has refresh, minimize and close buttons. Clicking a story opens it in your browser.
- Updates every morning at 7:00 and at logon through Windows Task Scheduler.

```
fetch_news.py ──> news.inc / weekly.inc ──> AIBrief Rainmeter skin on the desktop
     ▲
Task Scheduler: daily 7:00 AM + at logon (runs if missed)
```

## Requirements

- Windows 10 or 11
- Python 3.10 or newer (`py` launcher or `python` on PATH)
- Rainmeter 4.5 or newer. If it's missing, `setup.ps1` installs it with `winget`.

## Install

```powershell
git clone <this repo> ai-brief
cd ai-brief
powershell -ExecutionPolicy Bypass -File .\setup.ps1 -Name "YourName"
```

`setup.ps1` is safe to re-run. It:
1. creates `.venv` and installs `requirements.txt`
2. copies `config.example.json` to `config.json` (your personal copy, which git ignores) and saves your name
3. installs Rainmeter if needed and copies the skin into your Rainmeter Skins folder
4. runs one fetch, loads the widget and pins it to the desktop
5. registers two scheduled tasks: `AIBrief - Daily 7AM` and `AIBrief - At Logon`

**Where the skin goes.** Rainmeter's Skins folder isn't always in `%USERPROFILE%\Documents`. OneDrive or folder redirection
can move it. Setup tries these in order and uses the first one that exists:
1. `SkinPath` from `%APPDATA%\Rainmeter\Rainmeter.ini`
2. `%USERPROFILE%\Documents\Rainmeter\Skins`
3. your real Documents folder (wherever Windows has redirected it) plus `\Rainmeter\Skins`

If none of them exist, setup installs Rainmeter (if needed) and launches it once, then checks again. If there's still
nothing, it creates one, and it never creates folders under a OneDrive folder that doesn't exist on this PC:
- where Rainmeter looks (Rainmeter.ini's `SkinPath`, or Rainmeter's default `<Documents>\Rainmeter\Skins` if there's no
  `SkinPath`), if that path's OneDrive root actually exists
- otherwise `%USERPROFILE%\Documents\Rainmeter\Skins`

Setup prints every place it checked and the folder it chose. It creates `AIBrief\` and `AIBrief\@Resources\` and checks
they exist before copying anything. It saves the folder as `skins_dir` in `config.json`, so `fetch_news.py` writes
`news.inc` to the same place, and it prints `Test-Path` results for `AIBrief.ini` and `news.inc`.

If the chosen folder isn't the one Rainmeter looks in, setup says so. When Rainmeter is closed, it offers to update
Rainmeter's `SkinPath` (`-UpdateSkinPath` says yes without asking). When Rainmeter is running, it prints the manual steps
instead. To see which folder it would pick without installing anything, run `setup.ps1 -ResolveOnly`.

If setup fails creating the skins folder, your OneDrive may be paused or signed out; setup will switch Rainmeter to a
local folder automatically. It installs to `%USERPROFILE%\Rainmeter\Skins` (not synced by OneDrive), closes Rainmeter,
points its `SkinPath` there, and starts it again. It prints what happened and why.

If a path shows as `[missing]` when you think it exists, run `setup.ps1 -ResolveOnly -Diagnose`. For each path it prints
the length, every character code, any unusual characters (quotes, non-breaking spaces, control characters), and how much
of the path really exists. It also shows the PowerShell version and the script's encoding. The first line of every run
shows the setup version, so you can tell whether you're running the latest copy.

If you leave out `-Name`, setup asks for your name. Press Enter to skip it, and the greeting will just say "Good morning".
To change the name later, run `setup.ps1 -Name NewName`, or edit `user_name` in `config.json`.

## Using the widget

| Control | What it does |
|---|---|
| Click a story | Opens it in your default browser |
| ⟳ | Fetches news now |
| Bottom-right corner | Drag the small grip to resize: press, drag, release. The widget takes the new size when you let go (0.6x to 3x), and it remembers it. Right-click > Reset size goes back to 1x. |
| – / ⌄ | Minimizes the widget to its header, or expands it again. This is remembered. |
| ✕ | Closes the widget. To reopen it: Rainmeter tray icon > Skins > AIBrief > AIBrief.ini, or re-run `setup.ps1 -SkipFetch` |
| TODAY / WEEK | Switches between today's brief and the last 7 days |
| Drag | Moves the widget. Its position is saved. |
| Right-click | "Refresh news now", "Open log", "Open project folder", "Reset size" |

The widget re-reads its data every 15 minutes, and fetch_news.py refreshes it right after every run.
The greeting is worked out live from your clock: morning from 5 AM, afternoon from noon, evening from 5 PM.

## Configuration (`config.json`)

| Key | Meaning |
|---|---|
| `user_name` | Name used in the greeting. Leave it empty for no name. |
| `skins_dir` | Rainmeter Skins folder. Setup fills this in, so you normally leave it alone. |
| `ranker` | `heuristic` (default), `ollama`, or `claude` (a placeholder that falls back to heuristic) |
| `top_n`, `lookback_hours`, `max_per_source` | Stories shown, how many hours back the daily brief looks, and the most stories allowed from one source |
| `heuristic.*` | Scoring weights and keywords (see below) |
| `weekly.*` | Weekly brief: `enabled`, `lookback_days` (7), `top_n`, `max_per_source`, `w_recency`, and `history_candidates` (how many candidates each daily run saves for the weekly brief) |
| `ollama.*` | `url`, `model` (default `llama3.2:3b`), `top_k`, `timeout_seconds` |

### How ranking works

Each story's score is a weighted sum of five things:
- Hacker News points and comments, plus Hugging Face paper upvotes, all log-scaled (`w_points`, `w_comments`)
- how many distinct sources cover the same story, grouped by URL and by similar titles (`w_coverage`)
- the source's `weight` from `sources.json` (`w_source`)
- a keyword bonus for words like release, launch, model, safety, benchmark, open-source, regulation, funding (`w_keyword`, `keywords`, `keyword_cap`)
- recency, which fades linearly to zero over the look-back window (`w_recency`)

The "why it matters" line is the first sentence of the item's description, with the HTML removed and cut to 100 characters.

The **weekly** brief does a 7-day fetch (Hacker News, Hugging Face papers for each day, and the RSS feeds). It merges that with
candidates saved by the daily runs in `brief_history/`, then ranks everything with a weaker recency weight.

**Ollama (optional).** If `ranker` is `ollama` and Ollama is running, the top 15 candidates go to the local model. It rewrites
only the "why it matters" lines and never changes which stories are picked. If Ollama isn't reachable, the heuristic
summaries are kept silently. To set it up: install Ollama from ollama.com, run `ollama pull llama3.2:3b`, then set
`"ranker": "ollama"` in `config.json`.

Command-line options:

```powershell
.\.venv\Scripts\python.exe fetch_news.py                    # daily + weekly
.\.venv\Scripts\python.exe fetch_news.py --mode weekly      # just the weekly brief
.\.venv\Scripts\python.exe fetch_news.py --ranker ollama    # override the ranker once
.\.venv\Scripts\python.exe fetch_news.py --check            # test every source
```

## Sources (`sources.json`)

Each entry has:
- `name` and `type` (`rss`, `hn_algolia` or `hf_papers`)
- `url`
- `weight`: primary labs 10, curated aggregators 6, general tech news 3, raw paper feeds 2
- optional `limit`
- optional `ai_filter`, which keeps only items that mention AI (useful for general feeds like Techmeme)
- `enabled`: set it to `false` to switch a source off without deleting it
- optional `aggregator`: the source links out to other sites (Hacker News, Techmeme, TLDR AI), so the widget names the site actually linked, such as `reuters.com via Techmeme`. `short_name` sets the name used after "via" (Hacker News uses `HN`).

`blocked_domains` (top of the file) lists user-generated sites such as reddit.com, x.com and twitter.com. Any item linking to one of them, or a subdomain, is dropped from every source, including stories saved in `brief_history` for the weekly brief. Hacker News text posts (Ask HN) are skipped too. Blocked items are listed in `fetch_news.log`.

Notes on specific sources:
- Anthropic and Meta AI publish no official RSS feed, so they use the community mirrors at github.com/Olshansk/rss-feeds.
- Only reputable sources are included: lab blogs, established outlets, arXiv and Hugging Face papers, and curated newsletters. There are no Reddit feeds.

## Customizing the look

Colors (a navy and cyan "HUD" theme), fonts and sizes are at the top of `skin/gen_skin.py`. After editing:

```powershell
.\.venv\Scripts\python.exe skin\gen_skin.py
powershell -ExecutionPolicy Bypass -File .\setup.ps1 -SkipFetch
```

To change the size, drag the widget's bottom-right corner, or set `Scale=` (1 = normal) in `<Rainmeter Skins>\AIBrief\@Resources\settings.inc`.
Rainmeter already applies Windows display scaling.

## Files

| What | Where |
|---|---|
| Code and config | this folder: `fetch_news.py`, `config.json`, `sources.json`, `skin/` |
| Log | `fetch_news.log` (rotates at 1 MB x 3) |
| Archive | `brief_history/YYYY-MM-DD.json` (daily) and `week-YYYY-MM-DD.json` |
| Installed skin | `<Documents>\Rainmeter\Skins\AIBrief`. If OneDrive backs up your Documents folder, it's in OneDrive's Documents. |
| Widget data | `@Resources\news.inc`, `weekly.inc` and `settings.inc` inside the installed skin. These files are UTF-16, because Rainmeter garbles non-ASCII text in UTF-8. |

## Uninstall

```powershell
powershell -ExecutionPolicy Bypass -File .\setup.ps1 -Uninstall   # removes the scheduled tasks and the skin
winget uninstall Rainmeter.Rainmeter                                 # optional
```

Then delete this folder if you like.
