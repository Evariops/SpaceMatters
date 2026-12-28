# SPEC-16 — What may be deleted

> **Why this exists**: the app removes files, some of them for good. Each rule below started as a comment next to one check. This page puts them in one place, so that a new cleanup target or a new way to delete can be held against all of them.
> **Status**: ✅ **IMPLEMENTED** — [CleanupEngine](../../Sources/SpaceMatters/Scanner/CleanupEngine.swift), [CleanupDiscovery](../../Sources/SpaceMatters/Scanner/CleanupDiscovery.swift), [TemporaryFiles](../../Sources/SpaceMatters/Scanner/TemporaryFiles.swift), [CleanupController](../../Sources/SpaceMatters/ViewModel/CleanupController.swift), [ScanController](../../Sources/SpaceMatters/ViewModel/ScanController.swift).

## 1. The principle

**When in doubt, keep it.** A cache left behind costs some space until the next pass. A file removed by mistake may have had no other copy. Every check below therefore fails towards keeping: a path that cannot be resolved, a folder that cannot be read, a fact that cannot be established.

## 2. The cleanup pass

### 2.1 A name is never a reason

`bin` is where MSBuild writes, and also where a Python virtualenv keeps its interpreter and a team keeps its scripts. A target is offered on evidence:

| Target | Evidence required |
|---|---|
| Fixed locations (`~/.npm/_cacache`, `DerivedData`…) | The path itself: the argument is written next to it in the catalog |
| `bin/`, `obj/` | A `.csproj`/`.fsproj`/`.vbproj` beside it, **and** nothing at its top level that a build does not write. A `.sln` does not count: it sits at the repository root and builds nothing itself |
| `target/` | A `Cargo.toml` beside it |
| `node_modules/` | A `package.json` beside it, and no install for months: it comes back from the network, not from the source |
| Editor state of a workspace | The project it names is gone. On a volume that is not mounted, on a remote host, or behind a folder that cannot be read, nothing is known: it is kept |
| Temporary files | In the system's own temporary folders, the user's, and untouched for days, itself and everything inside |

### 2.2 "Regenerable" is a promise

`regenerable` means *all* of it comes back without the user doing anything unusual. When some of it may not — the Trash, orphaned editor state, temporary leftovers, a Maven repository that can hold hand-installed JARs — the row says "not only a cache", Select all skips it, and the confirmation names it with its reason.

### 2.3 The question is asked twice

Minutes can pass between the list and the click. Right before removing a path, the pass asks again what made it a candidate: is the project still gone, is the marker still there, does the folder still hold only build output, is the owning app still closed. A path that no longer qualifies is skipped and reported. Nothing is removed on the strength of what was true when the list was drawn.

### 2.4 The fence

Whatever produced the path, it must resolve, symbolic links included, to a place inside the target's fence (the home folder, or the temporary folders), and never to the fence itself.

What is mounted inside the home folder is not part of it: a disk image, a share or a virtual machine's files hold somebody else's data under a familiar path. The searches do not enter another volume, a path on another volume than the home folder is refused, and so is a folder with a mount point anywhere inside it, since removing the folder would empty what is mounted there. The mount points are read again for every target, and the volume of a path right before it is removed. When it cannot be established, the path is kept. Deleting a scanned folder, to the Trash or for good, is refused for the same reason: the scan leaves out what is mounted, so the size on screen does not announce it.

A target's own tool (`go clean -modcache`, `brew cleanup`) is preferred only when it does the job better than removing the folder.

### 2.5 For good, and one target at a time

The pass does not go through the Trash, and its confirmation says so. It needs only the ticked rows to be measured, not the rest of the list. While it runs it names the target and its rank, and it can be stopped: a removal ends between two items, a vendor's tool is told to wind up. What is gone is gone, what was not reached is listed as not touched. Leaving the screen stops nothing; quitting asks first. In the end each target says what was freed, measured again, and what stayed with the reason: in use, not readable, no longer eligible, on another volume.

Pruning containers follows the same rules through the engine's own commands. The confirmation names the volumes and the containers about to go (the first ten, then how many more): `--all` includes named volumes, and nothing regenerates their contents.

## 3. Deleting from a scan

- What will be deleted is resolved when the menu opens or the key is pressed, never when the dialog is answered: the map and the outline can change in between.
- The disk is then checked against what was resolved: if the item is gone, or a file has taken the place of a folder, nothing is deleted. A folder since replaced by a symbolic link never leads to the link's target.
- Shapes that stand for *part* of a folder — its loose files, the merged tail of a ring — do not offer to delete it.
- Moving to the Trash is immediate up to 10 items and 1 GiB, and asks beyond, whether it comes from the keyboard or from a menu. Deleting for good always asks, with the full path.
- Several items are one operation, with its progress and a Stop button. Stopping leaves alone the items it had not reached; in the middle of a folder being deleted for good, what is gone is gone, and the folder is read again to show what is left.
- Never during a scan, never on a VM or SSH scan, never the folder or the disk that was scanned.
- In a terminal, a confirmation only accepts a key pressed after it is on screen.

## 4. The record

Every removal, from the cleanup pass or from a scan, is written to `~/Library/Logs/SpaceMatters/cleanup.jsonl`: one line before it starts, one when it ends. The first line is what makes the second useful — a start with no end is a removal that was interrupted. The previous file is kept when it is rotated.

## 5. What an assistant can do

Nothing. The MCP server has no tool that deletes, and none that starts a cleanup. It can mark folders on the map; a person acts on them.

## 6. Adding a target

1. Name the evidence, and the case where the same name means something else.
2. Decide what the app does when it cannot tell. The answer is "keep it".
3. If any of it might not come back, set `regenerable: false` and say why in the note.
4. If the evidence can change while the list is open, give the target a `Proof`, so it is asked again.
5. Test the look-alike first: the folder with the right name that must survive.
