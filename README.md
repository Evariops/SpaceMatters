# SpaceMatters

A space usage visualizer for Disks, VMs, Kubernetes and even ssh. It scans fast, shows results while it scans, and keeps memory use low.

![swift](https://img.shields.io/badge/Swift-6-orange) ![macOS](https://img.shields.io/badge/macOS-15%2B-blue)

![Scanning a 327 GiB system volume: directory outline sorted by size, file-type breakdown and squarified treemap, filled in live — 4 million files in 23 seconds](docs/screenshots/scan-local-disk.webp)

## What it does

Pick a disk, a cluster, a VM, and SpaceMatters maps everything inside it as a squarified treemap, next to a directory outline sorted by size and a breakdown by file type. The view fills in live during the scan instead of appearing at the end, and keeps up afterwards: what changes on the disk is rescanned on its own. Sizes are what files occupy on the disk; when a file claims far more than it occupies, as VM images do, both figures are shown.

The map moves like one: scroll or drag to pan, pinch or turn the wheel to zoom, double-click a folder to dive in. The **Go** menu has Back (`⌘[`, or its equivalent on your keyboard) and Zoom Out (`⌘↑`), and `Esc` clears the selection.

Text too small, or too large? `⌘+` and `⌘−` resize the interface, `⌘0` puts it back.

## Beyond the local disk

The home screen lists everything worth analyzing, not just volumes.

![Home screen: internal disk, Low-Hanging Fruits safe cleanup, Podman virtual machines and Kubernetes contexts](docs/screenshots/home.webp)

- **Low-Hanging Fruits** — a cleanup pass over the usual suspects: Trash, `DerivedData`, npm and NuGet caches, stale files in `/tmp` and `$TMPDIR`, and friends. Caches come back on demand. The rows that may not (Trash, temporary leftovers, orphaned editor state, the Maven repository, which can hold JARs installed by hand) are marked "not only a cache" and never swept up by Select all. Cleaning deletes for good, without going through the Trash: it asks first, shows how far it is, can be stopped, and says target by target what went and what stayed. What makes a folder eligible is checked again right before it is removed ([the rules](docs/specs/SPEC-16-what-may-be-deleted.md)).
- **Virtual machines** — Podman machines, scanned from inside the VM.
- **Containers** — images, layers, containers and volumes of Podman or Docker, with what each one really frees, and a prune that says how much it is about to take, and names the volumes.
- **Kubernetes** — pick a kube context and see every PVC by namespace, provisioned capacity against actual usage, as the same treemap.

![Kubernetes view: 26 PVCs across 8 namespaces, capacity vs. used, with a per-PVC treemap](docs/screenshots/kubernetes-pvcs.webp)

## How it stays fast and lean

The scanner relies on [`getattrlistbulk(2)`](Sources/SpaceMatters/Scanner/FSAttr.swift), a syscall that returns many directory entries with their sizes in one call, so there is no `readdir` plus `stat` for every file. A pool of worker threads walks subtrees in parallel.

Memory stays low because the tree keeps one [`FSNode`](Sources/SpaceMatters/Model/FSNode.swift) per directory only. Files collapse into aggregates inside their parent folder, and [`ExtKey`](Sources/SpaceMatters/Model/ExtKey.swift) packs each extension into two integers, so no `String` is allocated per file.

Sizes are atomic counters propagated up the ancestor chain as each directory completes, and the UI reads them ten times per second. That is what makes the live view possible.

## Asking an LLM about your disk

Two ways. SpaceMatters itself sends nothing anywhere in either: it writes to your clipboard, or answers a program on this Mac. **Your assistant does**: folder names, sizes and dates it reads this way become part of the conversation, and go to whoever runs the model.

**Copy a briefing.** `⌘⇧C` puts a compact digest of the current view on the clipboard: totals, file types, and a tree budgeted to a few thousand tokens. Detail follows size rather than depth, single-child chains collapse, small siblings roll up, and folders carry what a size alone can't say — `cold:8mo` when nothing inside has been written since, `sparse`, or `cache:npm` when it's a location the app can safely empty itself. Paste it into any assistant.

**Or let a Claude session query the scan directly**, through a read-only MCP server. The ✦ button in the analysis toolbar sets it up — showing exactly what it will write first — or do it yourself:

```sh
claude mcp add -s user spacematters -- /Applications/SpaceMatters.app/Contents/MacOS/SpaceMatters --mcp
```

Setup also installs a skill that teaches the session how to read a scan and what the usual directories on a Mac actually are: which caches regenerate, which only *look* like caches and hold state you can't get back, and what is never safe to delete.

The session gets `overview`, `tree`, `top`, `types`, `find`, `aged`, `explain` and `cleanup_targets`. `find` is the one with no cheap shell equivalent — "19 `node_modules`, 6.7 GiB between them" is a single walk over the scan and a `find | xargs du` storm otherwise. `aged` answers the other half of any delete decision: regenerable *and* untouched for a year.

**If SpaceMatters is open, the session attaches to it** — no second scan, and it sees exactly the tree on your screen. Two more tools appear: `focus` moves the app to the folder being discussed, and `annotate` paints a verdict onto the treemap and the sunburst. Mark a folder `safe`, `review` or `keep` and its whole region takes that colour, with the reason on hover — a colour alone is never the argument, so the sentence behind it is required. Edit › Clear LLM Verdicts undoes the lot. Close the app and the same command falls back to scanning on its own.

The server scans once on the first call (`$HOME` by default, or pass a path) and answers from memory after that. **It cannot delete anything** — no such tool exists. Its output is a plan; the cleanup pass in the app is what acts on it, fenced and journalled. Anything it could not read, it says so rather than quietly under-reporting.

## In a terminal

No window to open — over `ssh`, or just faster than launching an app — the whole app runs in a terminal:

```sh
/Applications/SpaceMatters.app/Contents/MacOS/SpaceMatters --tui        # the menu
/Applications/SpaceMatters.app/Contents/MacOS/SpaceMatters --tui ~      # straight to a folder
```

With no path it opens the menu the window's home screen shows, minus SSH hosts: mounted disks, any path you type, Low-Hanging Fruits, Podman machines, the container engine, your `kubectl` contexts. Inside a scan it is the outline, filling in live: size, share, file count and last write per folder *and* per file, `s` to re-rank, `t` for file types, `i` for what a row actually is.

`/` finds folders by name across the scan ("19 `node_modules`, 6.7 GiB between them"), `T` ranks the largest, `A` the ones nobody has written to in six months — the questions the MCP tools answer, without an assistant. `c` copies the briefing. `m` opens the action menu, which doubles as the key legend, and `?` shows the rest.

**It deletes too.** `d` moves the selected row to the Trash, `D` deletes it for good, and the Low-Hanging Fruits screen empties the caches you tick — through the very same controllers and fences as the window, with a confirmation that names the size and the full path first, or for a cleanup every location it will empty, and every deletion recorded in `cleanup.jsonl`. If the terminal is too small to show the whole question, it is not asked. Nothing is removed mid-scan, nothing on a VM or SSH scan, and permanent deletion will not take `⏎` for an answer. A confirmation only takes a key pressed after it is on screen: a paste, or keys typed ahead, cannot answer it.

No curses, no TUI framework: plain terminal sequences, same binary, no extra dependency. Ctrl-Z and `fg` work from a shell with job control, the terminal comes back cooked whatever kills the process short of `kill -9`, and `SPACEMATTERS_TUI_ASCII=1` swaps the box drawing and bars for ASCII if your terminal draws ambiguous-width characters wide.

For scripts, `--scan`, `--briefing`, `--volumes`, `--containers`, `--k8s` and `--vm-scan` print and exit; `--help` lists them. They exit 1 when something could not be read, and 2 on a mistyped flag.

## Download

Grab the latest `.dmg` from the [Releases page](../../releases/latest), open it, and drag SpaceMatters into Applications.

The app isn't notarized (that needs a paid Apple Developer account), so Gatekeeper blocks it on first launch. Clear the quarantine flag once and it opens normally from then on:

```sh
xattr -d com.apple.quarantine /Applications/SpaceMatters.app
```

## Updates

SpaceMatters updates itself in place via [Sparkle](https://sparkle-project.org) — that first-launch dance never comes back: updates are verified by a signature pinned inside the app and released from quarantine by the updater, and the Full Disk Access grant survives them.

Nothing runs before you opt in. On the second launch the app asks whether it may check for updates automatically; decline and it never checks on its own. "Check for Updates…" in the app menu works on demand either way. Fetching the update feed and archive from this repository's Releases is the only request the app makes on its own account — no telemetry, nothing is sent. The tools it runs for you do use the network, when you open a view that needs them: `ssh` to the host you typed, `kubectl` to the cluster you picked, `podman` or `docker` to their engine.

## Good to know

- This project is vibe-coded.
- Feedbacks are welcome ;)
- The scan stays on the volume you picked and does not cross into mounted filesystems (swap, Preboot, external disks, DMGs), like `du -x`.
- Symlinks are counted by their own size and never followed, so no cycles.
- Files with hard links are counted once per link by default, as WinDirStat and `du -l` do. Switch the toolbar to **Exact** to count them once: that total matches `du -skx` in testing.
- Scanning system locations may require granting access. Entries that cannot be read are skipped and reported as a skipped count.
- Memory holds folders, not files: the files of a folder are read when you zoom in on it, and drawn as one block until then.

## Requirements

macOS 15 or later. The released app is built for Apple Silicon only.

To build it yourself: a Swift 6 toolchain (Xcode 16 or later), then `./Packaging/bundle.sh`.
