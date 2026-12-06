# The models: TLA+ and SPIN

Audience: whoever changes the native store's locking, deferred sync or eviction, or the release
pipeline, or doubts them.

`tla/` holds TLA+ models of the native store's locking (`StoreLocking.tla`), its deferred sync
(`StoreDeferred.tla`) and its eviction (`StoreEviction.tla`), and of the release pipeline
(`ReleasePipeline.tla`); `spin/` holds their Promela ports, which `store-model.yml` model-checks
with SPIN (`.github/scripts/spin.sh`). The sections below say what each models, what it found and
what it leaves out.

The Lean proofs that were here (the step cache's replay, keys and enforcement, the regex matcher's
termination, the `hashFiles()` walk, and their ties to the code through `globoracle` and
`keyoracle`) were removed on 2026-12-06; they are in the repository's history before that date.
`runner/src/native/testdata/step_keys.tsv`, which `keyoracle` wrote, stays as fixed test vectors
for the native key.

## The store's locking, in TLA+

The native step cache's design takes a store operation as one step on whole entries, in any order:
a publish is one rename of a complete entry, an eviction one entry removed, a reader takes an entry
whole or misses, and which of two racing writers wins does not matter. Those are hypotheses about
the system calls under it, with several runners sharing one store and any of them dying between any
two calls. `tla/StoreLocking.tla` is a TLA+ model of that layer, and what it shows is what lets the
cache treat entries as whole. It is
checked with SPIN, safety and liveness, on a Promela port of the module that reaches exactly the
same states ("The store's locking, in SPIN", below), and so are the other modules,
`StoreDeferred.tla`, `StoreEviction.tla` and `ReleasePipeline.tla`. The `.tla` files are the
documented models and are no longer machine-checked: until #496, #499 and #504 TLC checked them,
and the ports were held to TLC's state counts in every configuration and mutant; since TLC was
removed, SPIN is the only checker and its counts are the reference.

```
.github/scripts/spin.sh   # SPIN 6.5.2: every module's configurations and mutants
# (as many at once as the cores and memory it is given allow; SPIN_JOBS=N fixes the number)
```

CI runs them (`store-model.yml`) on pull requests and pushes that touch `runner/src/native/Store.zig`,
`Backend.zig`, `layers.zig`, `evict.zig`, `volumes.zig`, `oci/Store.zig` or the model, and weekly with
the proofs. It is not a proof: SPIN explores every state of a bounded instance, and the bounds
are below. (The TLC figures below are from when TLC checked the module.)

**What is modelled**, each action citing the code it stands for (file:line, in the module):

- `Store.lockKey`: `keys/<key>.lock` made if missing, `LOCK_EX | LOCK_NB`, polled, the lock kept
  only on the inode the path names now (`sameFile`), a step's wait ended by a cancel. A lock file
  is an inode with an identity, so a file `collect` deleted and a runner made again is a new one.
- `Store.open`: the entry's lock opened, `LOCK_SH` (blocking: it waits out an eviction), the path
  checked again, the entry read (`readEntry`); a broken one closed and evicted by name, and
  `error.Invalid` (the step runs uncached, `Backend.claimKey`) when another job holds it.
- `Store.publishTimed`: `layers/.tmp-<key>-<n>` made, the record written, the lock made and held
  shared, the upper renamed in, the tree's data written back (`writeBack`), the meta written, every
  file and directory fsynced (`syncEntries`, or `syncfs` for a large tree: one step, as they promise
  the same), `renameat2(RENAME_NOREPLACE)`, and its `errdefer` (the upper put back, the temporary
  entry removed, or left when it cannot be). A sync may fail, and the publish then fails with it.
- `Store.syncLayers`, at the end of a job that published a step's layer: `layers/` fsynced, so the
  renames so far survive a crash. Nothing else syncs them, so until then a crash may lose one, and
  the entry is a `.tmp-` again. A build layer's publish does not ask for it (`Backend.published` is
  a step's), so a crash may lose that rename: a miss, not a fault.
- `Store.checkOncePerBoot`, before a job's first step: the `boot` mark looked at, and for the first
  job of a boot `gc.lock` waited for, every entry's tree held against its meta, one that differs
  evicted, the mark written. The other jobs wait for it.
- `Store.evict`: the lock by name, `LOCK_EX | LOCK_NB`, the path checked again (`sameFile`),
  renamed to `.dead-<n>` by name, removed under the lock; an entry without a lock file taken
  without one.
- `Store.collect`: `gc.lock`; `.dead-` removed; `.tmp-` removed only when its key's lock is free
  (taken, and held while it is removed); an entry that does not look whole (`entryLooksWhole`, an
  older `store_format`'s among them, since #317 the last bump) evicted; past the cap any entry no
  job holds (the LRU order is over-approximated: any may go); `dropKeyLocks`.
- `removeTree` as `std.Io.Dir.deleteTree` does it: entries deleted one at a time, in any order,
  through the descriptor it opened (so a directory renamed meanwhile is emptied where it went), the
  tree's contents before the tree, the directory removed by its old name last, a missing name no
  error.
- The callers: `Backend.claimKey` and `publishTop` (a step's key held from the claim through its
  publish), the job's end (its layers let go, then `collect`), and `layers.zig` (a Dockerfile
  build's layer: `open` without the key's lock, a publish, and on a lost race `open` again).
- Flocks per open file description, not per process: a job that holds a layer and opens it again
  holds two locks, and closing one keeps the other.
- A process crash between any two actions (its flocks released by the kernel, its files left), a
  machine crash (every process; the data no one synced: the record and meta are taken to survive
  and the tree not, the worst case for a reader; any publish's rename no `syncLayers` covered, in
  any subset; other metadata is kept in order, as a journal keeps it, so a crash keeping less is a
  crash at an earlier state), after which each runner starts one job of one step, the first of a
  new boot, and a hand changing a published entry's record without changing its length (seen only
  by `open`'s sha256).

**What is checked**:

| Property | Says |
|---|---|
| `NoBadRead` | a job never takes (replays, or stacks as a build layer) an entry that is not published, every file there, its tree whole |
| `HeldIntact` | an entry a job holds stays published and whole until the job lets go: never evicted, renamed or emptied under it |
| `KeyMutex` | at most one process runs a step's key at a time |
| `NoWrongValid` | in no state, after any crash, is there an entry `readEntry` would accept whose tree is not whole |
| `NoLostUpper` | a step's upper is never deleted under it by another process |
| `OnePub` | one entry per key |
| `NoBuildLost` | a build that built its layer gets one: its own published, or the one another builder stored |
| `NoLostPublish` | a crash loses no rename of a step's layer whose job had finished (`syncLayers`) |
| `OldGoes` | an entry an older format left is gone once the jobs have ended, no key reaching it |
| `WaitEnds` | a claim waiting on its key's lock gets it, is cancelled, or its process dies: a holder that finishes or crashes lets it go on (weak fairness of each process) |
| `AllEnd` | every job ends, so no blocking flock waits for ever |

And eight mutants, each the code with one guard taken away, which SPIN must reject with the
invariant the configuration's first line names (`spin.sh` fails if it does not, so a model that
could no longer see a broken protocol fails CI): `StoreLocking-unlocked-build.cfg` (`layers.zig`'s
publish without the key's lock, as it was: `NoWrongValid`), `StoreLocking-unchecked-evict.cfg`
(`Store.evict` without `sameFile` after its exclusive lock, as it was: `HeldIntact`),
`StoreLocking-no-sync.cfg` (`publishTimed` without its sync: `NoWrongValid`),
`StoreLocking-sync-ignored.cfg` (`publishTimed` going on after a sync failed: `NoWrongValid`),
`StoreLocking-no-dir-sync.cfg` (a job's end without `syncLayers`: `NoLostPublish`),
`StoreLocking-no-boot-check.cfg` (`StoreLocking-boot-check.cfg`, which must hold, without
`checkOncePerBoot`: `NoBadRead`) and `StoreLocking-publish-first.cfg` (`layers.zig`'s publish under
the key's lock but publishing before it looks the key up, as #299 had it: `NoBuildLost`). The
eighth is liveness's: `StoreLocking-evict-keeps-lock.cfg` (`Store.evict` without its deferred
close, so an `open` waiting on the evicted lock file waits for ever: `AllEnd`), there to show the
fairness the liveness checks assume is no stronger than the module's ("The store's locking, in
SPIN").

**The deferred sync** is a module of its own, `tla/StoreDeferred.tla` (`StoreLocking` models a
publish that is durable when it is renamed in, which `Store.publishTimed` still is without
`defer_sync`), checked with SPIN on its port, `proofs/spin/StoreDeferredModel.pml`, made as the
others are. A publish there is renamed in with a meta that says `pending` and names the boot;
the job's next publish makes the previous layer durable (the data's sync through the job's descriptor,
then the durable meta renamed over it, then its directory's fsync), and its end the last, after its
result was reported. A machine crash keeps the synced data and the committed meta, and may lose a
rename no directory sync covered. Within a boot a pending layer's write-back may fail and its pages be
dropped (`WbLoss`); the writer's settle then fails and poisons the layer whoever holds it
(`PoisonOnFail`), a runner may be killed (`MaxRunnerCrashes`), and reader jobs hold what they open.
Only the publishing job takes its own pending layer (`OwnerOnly`); `collect` evicts one nobody owns or
holds. Safety: `NoWrongValid` (no other job's lookup, at any instant, takes a layer whose tree is not
whole, no reader holds one, and nothing durable has a broken tree), `NoLostPublish` (a layer of a job
whose end has finished survives a crash that follows, unless a failed sync evicted or poisoned it:
between the result and the end's sync it may not, which is the one promise that changed), and
`MarkedHasData`. `StoreDeferred.cfg` (two runners, a reader, two layers a job, a machine crash, a
killed runner, a failed sync) holds; five mutants must fail: `-trust-pending` (no boot check, any job
takes a pending layer: `NoWrongValid`), `-mark-first` (the durable mark before the data's sync:
`NoWrongValid`), `-no-end-sync` (an end that leaves its last layer pending: `NoLostPublish`),
`-no-poison` (any job takes a pending layer and a failed settle does not refuse it: `NoWrongValid`) and
`-shared-pending` (a failed settle refuses its layer but any job takes a pending one: `NoWrongValid`).
With `OwnerOnly` the poison protects a holder's later lookups only, so the model cannot tell it from
the ownership rule; it is kept for the layers a job already holds, and `StoreDeferred-owner-only.cfg`
(`PoisonOnFail = FALSE`, `OwnerOnly = TRUE`) must hold: the ownership rule is sufficient alone in
the model. SPIN's states were TLC's plus one while TLC ran (the module has no symmetry and no fairness):
`StoreDeferred.cfg` 36,661 and 36,662, `-owner-only` 34,601 and 34,602, and the five mutants, run
to the end with `TypeOK` alone, 1,851, 109, 4,123, 4,555 and 2,559 (`-mark-first`, `-no-end-sync`,
`-no-poison`, `-shared-pending`, `-trust-pending`), each one more in SPIN; each fails with the
invariant it names in both.

**The shared settle** (#521, `Store.settleEnd`): the jobs' ends may share one `syncfs`. A job's end
joins the batch being gathered (`JoinBatch`), the batch's `syncfs` begins for those that joined
(`BatchStart`, one at a time; a job that comes while it runs joins the next) and ends (`BatchEnd`): it
fails if any layer of the batch lost its data or the disk fails it, and every live job of the batch
then poisons its layer as `SettleD`'s failure does; it succeeds only with every layer's data on disk,
and each job then commits its own durable meta. The model's `syncfs` reports what each job's own
descriptor would, which is what the settle descriptor's rule in `Store.end_batch` gives (it took the
superblock's error state no later than any job of the batch, and keeps when it last failed), as
`SettleD` relies on the job's descriptor. `StoreDeferred.cfg` and `-owner-only` have it on
(`BatchAtEnd`), with 50,066 and 47,725 states; `StoreDeferred-unbatched.cfg`, the same bounds with
each end syncing alone (`RUNNER_NATIVE_SETTLE_WINDOW_MS=0`, the model as it was before), reaches the
36,662 states `StoreDeferred.cfg` had, so the port's other actions are unchanged. The mutants above
keep the per-job settle, which the job's next publish still uses. `-batch-mark-first`
(`BatchSyncFirst = FALSE`: a job's end that joins a batch and marks its layer durable before the
batch's `syncfs`) must fail `NoWrongValid`. Two more were checked by hand and not kept, as the
model's own guards: a failure that poisons only one job of the batch, and a success that looks at
only one job's tree; both fail `NoWrongValid`.

**Bounds** (the processes run one job each; a job's steps pick their keys freely):

| Configuration | Runners | Keys | Steps a job | Process crashes | Machine crashes | Hand's changes | Sync errors | Checks |
|---|---|---|---|---|---|---|---|---|
| `StoreLocking.cfg` | 3 | a step's, a build's | 1 | 1 | 0 | 0 | 0 | safety, with the runners' symmetry |
| `StoreLocking-crash.cfg` | 2 | a step's | 1, and 1 after the crash | 1 | 1 | 1 | 0 | safety, with the runners' symmetry |
| `StoreLocking-faults.cfg` | 2 | a step's, a build's, an older format's | 2 | 1 | 0 | 1 | 1 | safety, with the runners' symmetry |
| `StoreLocking-boot-check.cfg` | 2 | a step's | 1, and 1 after the crash | 0 | 1 | 0 | 0 | that the check after a boot is what keeps a job from a lost tree, with the publish's sync off |
| `StoreLocking-liveness.cfg` | 2 | a step's, a build's | 1 | 1 | 0 | 1 | 0 | safety and liveness, no symmetry |

One step key is enough for the protocol: keys share nothing but `collect` and `gc.lock`, so a
second step key adds interleavings, not cases. The build key is there for `layers.zig`'s path, which
holds no key lock while it builds; a crash sees nothing in it a step's publish does not show. Two
steps a job give a job a layer it holds while it goes on (and opens again: two flocks on one file).
Everything at once would be too large to check in CI (over 30 million states, unfinished after 10
minutes, with a build key and two steps a job beside a machine's crash), so `-crash` has the
machine's crash with one key and one step, and `-faults` the two steps, the build key, a sync error
and an older format's entry without it: no run has two steps a job and a machine's crash together.
Each configuration is two minutes or less on a laptop ("cowbird", 12 threads, `-workers auto`,
`-Xmx8g`, 2026-11-07), and on GitHub's 4-core runner about 1.5 times that:

| Configuration | Distinct states | Depth | Time | Without the symmetry |
|---|---|---|---|---|
| `StoreLocking.cfg` | 2,754,585 | 112 | 56 s | 16,495,442 (5.99 times: 3 runners, 6 orders) |
| `StoreLocking-crash.cfg` | 7,337,252 | 140 | 1 min 53 s | 14,674,008 (2.00 times) |
| `StoreLocking-faults.cfg` | 5,379,277 | 142 | 1 min 28 s | 10,758,378 (2.00 times) |
| `StoreLocking-boot-check.cfg` | 191,178 | 136 | 5 s | 382,279 (2.00 times) |
| `StoreLocking-liveness.cfg` | 167,362 | 74 | 23 s | (no symmetry) |
| the seven mutants | under 50,000 each, to the first violation | | seconds | |

**The runners' symmetry** (`ProcSymmetry`, safety only): TLC keeps one state of each set of states
that differ only in which runner is which, which is sound only if nothing in the model tells the
runners apart. Before the times above it did not hold: `collect` and the check after a
boot took the next directory of their listing with a `CHOOSE` over its ids, which name the runner
that made it, so readdir's order was by the runners' names. `StoreLocking-boot-check.cfg` then had
536,011 states without the symmetry and 205,674 with it, fewer than the 268,006 sets of at most two
that two runners leave: TLC left behaviours of the model unexplored, and `-crash` (19,218,025
states without it, 6,545,285 with) and `-faults` the same way; their counts even varied from run to
run (`-crash` 6,543,505 to 6,547,430, `-faults` 4,582,934 to 4,610,311), as which state of a set TLC
kept depended on which its workers found first. The order is now the lister's
(`First`): by the step that made a directory, its epoch, and the lister's own before the other
runners', with two other runners' directories alike in all three in either order. Nothing else names a
runner: the `CHOOSE`s left are over keys, or over `Pub(k)`, which has one entry at most (`OnePub`). The
counts above show it: without the symmetry, every configuration has twice its states with it (two
runners), less the few hundred states that swapping the runners leaves as they are (77 to 496), or
six times (three). Two
other fixed orders were measured and left: by step and epoch alone, ties in either order (9,206,560
states for `-crash`), and each runner's directories in order but the runners' interleaved
(15,031,366, more than the model without the symmetry takes). Each is as arbitrary as readdir's, and
the one taken is the cheapest that is sound. The mutants have no symmetry, and each still fails with
its invariant. A bug only the runner `p1` has (`evict` without its `sameFile`, in
`StoreLocking-unchecked-evict.cfg`'s bounds with the check on for the others) is found with the
symmetry too (`HeldIntact`, 19,826 states; 39,506 without).

Two larger runs were made while the model was written and are left out of CI for its time: three
runners with a hand's change (6.7 million states, 3 minutes, no error), and three runners with two
steps each, stopped unfinished at 3 million states with no error. The
model folds a process's purely local steps (choosing the next key, the poll's sleep) into the
actions around them, which removes interleavings without removing a behaviour.

It says nothing of what a publish's order among its own files buys since #309 (the tree's data, then
the meta, then the fsyncs, in one journal commit): nothing of a `.tmp-` entry is visible, so the
order before the rename cannot change a safety property, which is what the model confirms by
modelling it. Its cost is measured in #309; the disk's side of it is the store's crash test, on a
real ext4 (`.github/scripts/store-crash.sh`).

**What it found**: two races, both in the code since P2 and P7, both fixed with a test that fails
without the fix.

1. *A build layer's publish without its key's lock.* `collect` takes a `.tmp-` entry whose key's
   lock is free for a dead runner's, but `layers.Store.publish` (a Dockerfile build's layer, P7 on
   P2's store) held no key lock. TLC's trace (16 states, `StoreLocking-unlocked-build.cfg`): runner
   1 builds a layer, and `Store.publish` has written the record and meta and made and locked the
   lock file in `layers/.tmp-<key>-<n>`; runner 2's job ends, its `collect` finds the key's lock
   free and starts `removeTree` on the entry, deleting its lock file; runner 1 moves its upper in,
   syncs, and `renameat2` makes the entry visible. It is published without a lock file, so no job
   can hold it (the builder's shared lock is on the unlinked file) and the next eviction removes
   it from under the builder; with the deletions in another order the entry is visible with a
   half-deleted tree, which `readEntry` (it does not look inside the tree) accepts, or the
   builder's upper is deleted under it. Fixed by taking the key's lock around
   `layers.Store.publish`, as `claimKey` does for a step; `Store.publish` now says its caller holds
   it. Test: "a layer is published under its key's lock" (layers.zig).
2. *An eviction that renamed away the wrong entry.* `Store.evict` opened the entry's lock file by
   path, took it `LOCK_EX | LOCK_NB`, and renamed `layers/<key>` by name, without checking the lock
   was still on the file the path names, as `open` and `lockKey` do. TLC's trace (48 states,
   `StoreLocking-unchecked-evict.cfg`): runner 1 publishes a build layer and its job ends; a hand
   changes the entry's record; runner 1's `collect` opens the entry's lock file to evict it (the
   cap); runner 2's `open` finds the record broken and evicts the entry itself; runner 2 builds the
   layer again, publishes it and holds it; runner 1's exclusive lock on the old, unlinked lock file
   succeeds (no one holds that file), and its rename takes runner 2's new entry. Any reason
   `readEntry` fails (a disk that filled, a part cut short) does as well as the hand. Fixed:
   `evict` checks `sameFile` after the lock (`Store.evictOpened`). Test: "an eviction whose entry
   went meanwhile leaves the one published since" (Store.zig).

A third race the store's stress test (`runner/src/native/store_stress.zig`) found, and the model
then took in. With the key's lock, `layers.Store.publish` still published first and looked the key
up only once `renameat2` refused, as the code had it before the lock: the model counted a build
that then found nothing as a legal outcome. But the key's lock does not keep `collect` out: runner
1 publishes a build layer and its job ends; runner 2 builds it too, takes the key's lock, and its
rename is refused; runner 1's `collect` evicts the layer, which no job holds; runner 2's lookup
misses, and its build fails with a layer it built and none stored (TLC's trace,
`StoreLocking-publish-first.cfg`, under 4,000 states). `NoBuildLost` is the property, and
`BuildLooksUpFirst` the fix: under the key's lock, the key is looked up first, so a layer that is
there is used and one that is not cannot appear before the publish.

Bringing the model up to #309, #310 and #317, with the machine's crash now losing renames and the
jobs after it running through `checkOncePerBoot`, found no new race in the layers' protocol, which
is the result: every configuration holds. It found three things worth saying. An older format's
entry does not "age out under the cap", as the docs said: it is not whole to `collect`, so an
upgrade across a bump empties `layers/` at its first job's end (`OldGoes`; the docs are fixed). A
Dockerfile build layer's rename is not synced by `syncLayers`, as `Backend.published` is set only by
`publishTop`: a crash can lose it, which is a miss and not a fault, and `NoLostPublish` covers steps
alone. And `Rt`, the model's `removeTree`, left an evicted entry `dead` and empty for ever, as it
compared against the name before the rename; nothing looked at that state until `OldGoes` did.

A fourth thing it turned up is about the model, not the code: a flock belongs to an open file
description, and the first version of the model, which kept one lock per process, reported a
held layer evicted that the kernel would have protected.

**What it does not model**: the keys' meaning and the record's content; a
step's parent being in the store (each key here stands alone); the bytes a meta counts (the stress
test found `publish` measuring a tree while the kernel still wrote it back, a block short: a
tree whole on disk, counted low against the cap, and now measured after the `syncfs`); the LRU
order and the byte cap
(over-approximated by "any entry may go"); `layerDigest`'s file (written aside and renamed, never
read by `open`); the rootfs, the provisioning store (`oci/Store.zig`) and flattening, which write
into the job's own directory; a hand deleting an entry's lock file (`evict` would then remove an
entry a job holds: the store is the runner's alone, `Store.prepare`); readdir returning an entry
twice; and more runners, keys or steps than the bounds.

### The store's locking, in SPIN

CI checks `StoreLocking` with SPIN 6.5.2, its only checker: `proofs/spin/StoreLockingModel.pml`
is the module in Promela, action for action, and `.github/scripts/spin.sh` checks every
configuration, liveness among them, and every mutant with it, side by side on the machine's cores.
`StoreLocking.tla` stays the documented model, no longer machine-checked:
the actions above, their comments and the code they cite are the module's, and the port says only
how it encodes them.

**Kept in step.** A change to one is a change to the other, in the same pull request:

- The configurations are the `.cfg` files. `proofs/spin/cfg.py` writes each
  `proofs/spin/<Module>*.pml` from the `.cfg` of the same name (constants as `#define`s, the
  invariants and temporal properties it lists, the "must fail" line), and `spin.sh` fails when one is stale, missing or left
  over, so the two have the same configurations and mutants. A new mutant is a new `.cfg`, then
  `cfg.py`.
- Each configuration that must hold says how many states SPIN must find (`spin-states:`, the
  reference). It was TLC's count without the symmetry or the view, plus SPIN's first state (before
  `init` sets the variables), while TLC still ran, and every one matched; it is SPIN's count now.
  A change to the model changes the TLA+ module, its documentation, and the Promela together,
  and the new count goes into the `.cfg` with the reason it changed: a count that moves when the
  model was not meant to change means the Promela did.

**Faithful, by the counts** (while TLC checked the module too). With partial order reduction off
and no symmetry (SPIN has none), SPIN's states were TLC's without the symmetry, plus one, in every
configuration, including each mutant run to the end with its invariant off:

| Configuration | TLC, no symmetry | SPIN |
|---|---|---|
| `StoreLocking.cfg` | 16,495,442 | 16,495,443 |
| `StoreLocking-crash.cfg` | 14,674,008 | 14,674,009 |
| `StoreLocking-faults.cfg` | 10,758,378 | 10,758,379 |
| `StoreLocking-boot-check.cfg` | 382,279 | 382,280 |
| `StoreLocking-liveness.cfg`, its safety (TLC has no symmetry there) | 167,362 | 167,363 |
| the seven mutants, no invariant | 521,379, 1,593, 1,034, 6,683, 3,814, 46,604, 8,040 | each one more |

And every mutant fails with the assertion of the invariant its first line names. What makes the
counts equal: each variable of the module is a variable here, its sets bit masks over the same
elements and its strings numbers (the encoding is in the port's header), nothing else is in SPIN's
state (the runners' and the environment's program counters stay at their loops' heads between
steps, and the temporaries a step uses are `hidden` or set back to 0), and each action is one
step: a `d_step`, or for a choice the module makes with `\E` over directories or subsets, an
`atomic` that chooses and then does the rest in one `d_step`. A deadlock is the same to both: the
runners are never at an end label, and the module's step of a terminated system is the
environment's. Where the module's `CHOOSE` picks among more than one value (`dropKeyLocks`' next
key, with two keys), SPIN takes the least; the counts for `StoreLocking.cfg` and `-faults` show
that TLC's choice gives the same graph.

**Liveness, with the module's fairness.** `Spec`'s fairness is `WF_vars(Proc(p))` for each runner:
a runner that can take a step of its own keeps taking them, and nothing forces a process's crash,
the machine's or the hand's change. SPIN's weak fairness (`pan -f`) is of processes: a process
that has a step it can take from some point on takes one. The port makes the two the same. A
runner's process has the steps of `Proc(p)` and nothing else (each runner's `Crash` is the
environment's, which leaves the states as they were, and every step of `Proc(p)` changes the
state), so it is enabled exactly when `Proc(p)` is. The environment is a process too, and SPIN's
fairness would force its crashes and changes; built for liveness (`spin -DLIVENESS`), it can
also take a step that changes nothing, in any state, as `[Next]_vars` lets TLA+ stutter, so it is
never forced to do anything else. The properties are LTL (`ltl WaitEnds`, `ltl AllEnd`, from
`~>` and `<>`), and `spin.sh` checks each alone (`pan -a -f -N <property>`) once the
configuration's safety search has found its count. The stutter is not in that safety search, which
then sees a deadlock as TLC does.

The fairness is no stronger than the module's: `StoreLocking-evict-keeps-lock.cfg` (an eviction
that never lets its lock go, so an `open` that waits on it waits for ever) must fail `AllEnd`, and
fails it with SPIN as with TLC. Without the stutter, SPIN's fairness forces the environment to
crash the waiting runner, and SPIN finds no error in the mutant. With the stutter, SPIN and TLC
agree on every verdict: both properties hold in `StoreLocking-liveness.cfg`, and in the mutant
`WaitEnds` holds and `AllEnd` fails (TLC, each property alone, 169,970 states either way).
`StoreLocking-liveness.cfg` took TLC 46 s and 2.8 GB (`-workers auto`); SPIN takes 0.6 s for its
safety search and 2 s (`WaitEnds`) and 12 s (`AllEnd`) for its properties, about 570 MB each (the
hash table, `-w26`), compiles aside (laptop, 2026-11-11, load 15 from other work).

**Time**, `StoreLocking-crash.cfg` on the laptop (cowbird, 12 threads, 2026-11-07, load under 4):

| | laptop | 4 cores (`taskset -c 0-3`) |
|---|---|---|
| TLC, with the symmetry (7,337,252 states), `-workers auto`/`4`, `-Xmx8g` | 111 s | 217 s |
| SPIN, one core, exhaustive (14,674,009 states) | 22 s | 22 s |
| SPIN, `-DNCORE=4` (`spin -DNOHIDDEN`) | 11 s | 12 s |
| SPIN, `-DNCORE=8` | 8 s | |
| compiling `pan.c` (gcc 15.2, `-O2`) | 10 to 14 s | |

Every module, one configuration after another on the laptop, compiles included (2026-11-11, load
2 to 9 from other work; TLC as the removed `tlc.sh` ran it, with its symmetry and view,
`-workers auto`), the measure that took TLC out:

| Module | TLC | SPIN, one core | TLC's memory | SPIN's |
|---|---|---|---|---|
| `StoreLocking`, 13 configurations | 298 s | 160 s | 3.5 GB | 2.3 GB |
| `StoreEviction`, 13 | 71 s | 53 s | 3.2 GB | 1.6 GB |
| `ReleasePipeline`, 11 | 126 s | 58 s | 3.0 GB | 0.8 GB |
| `StoreDeferred`, 7 | 9 s | 9 s | 0.6 GB | 17 MB |

and the whole of `spin.sh`, side by side on the laptop's 12 threads, takes about 65 s
(`StoreDeferred`'s seven are small enough that both tools' time is start-up and compiling). Most
of a small configuration's time is gcc's: each process's actions share one copy of the invariants'
code (the port's header says how), which took `ReleasePipeline.cfg`'s compile from 17 s to 3 s, and
a mutant's hash table is 32 MB (`-w22`), not 512, as its search stops at the first violation.
`spin.sh` runs the configurations side by side, one a core, rather than SPIN's multi-core search,
which is faster for one configuration but needs every temporary in the state. Partial order reduction is off: it reduces nothing (every step
reads or writes the shared store) and costs a quarter of the time. Bitstate and hash compaction
(`-DBITSTATE`, `-DHC4`) are not used: on `-crash` they missed 470 and 134,163 states.


### Eviction beside the layers

`tla/StoreEviction.tla` is the protocol of `runner/src/native/evict.zig` and what it shares with
`volumes.open`, `oci.Store.hold` and `ensure`: entries whose lock is beside them (`<dir>.lock`), held
shared by a job for as long as it uses the path, and which an eviction removes, so that whoever
takes one must check it is still the file the path names. A volume is made in place, a tree aside
and renamed in. One volume can be inside another's directory (`<key>` and `<key>/runner`), whose lock
file then goes with the outer one's rename and is in a place a job can write: the job holding the
outer volume may leave anything at that name (`Plant`). A `-nested` configuration has that case. It
does not plant over a lock a job holds: that job's volume is inside this one's, which can delete it
whatever a lock says, so no protocol here can keep it. A rename to a dead name has two directories,
and the model tells them apart: where it went, and where it came from, which for a volume is
another. And a dead tree may fail to go.

| Property | Says |
|---|---|
| `HeldWhole` | what a job holds is what the path names, and nothing of it was deleted, until the job ends |
| `NamedWhole` | no name ever names a tree something was deleted from, whatever crashes |
| `OneMaker` | two jobs do not make one tree at once |
| `NotPinned` | nothing a job leaves at the inner lock's name keeps a volume from going |
| `PassGoesOn` | a dead tree that will not go ends no pass |
| `LocksExclude` | flocks as the kernel gives them, the model's own check |
| `AllEnd` | every job ends |

Mutants, each with a guard taken away: `-no-recheck` (no `sameFile` after a job's lock:
`HeldWhole`), `-no-down-check` (`ensure` taking what it made to be there, once exclusive became
shared, which `flock` does not do atomically: `HeldWhole`), `-no-lock` (an eviction by age alone:
`HeldWhole`), `-no-inner-lock` (an eviction without the inner volume's lock: `HeldWhole`),
`-delete-first` (deleting before the rename: `NamedWhole`), `-no-rename-sync` (deleting before the
rename is on disk: `NamedWhole`), `-area-sync` (a later pass syncing only the area's directory:
`NamedWhole`), `-planted` (stopping at what a job left at the inner lock's name: `NotPinned`),
`-stuck-stops` (a pass that ends at a dead tree it cannot remove: `PassGoesOn`).

**What it found.** A runner renames a tree to `.dead-<n>` and dies before it syncs that rename;
another runner's pass finds the dead tree and starts deleting; a machine crash keeps the deletes and
loses the rename, and the name comes back on a tree half gone. On ext4 the journal's order rules that
out; on a filesystem that does not promise it, nothing else did. `removeDead` now syncs the filesystem
before it deletes anything there, whoever made the dead name (`StoreEviction-crash.cfg` found it, in
24 states). Syncing the area's directory alone, the first fix, was not enough: a volume's rename has
another source directory, which a model that told the two apart showed in 25 states.

**What it does not model**: how `removeSome` goes through a dead tree (a tree goes in any order here;
its descriptors, and the `.cut-` names that move what is deep to the top, are the code's and its
tests'); time (a sync of any length is one step, so the budget is not here); sizes, the caps and the
order of eviction (any entry may go, which over-approximates the LRU); the blobs, whose lock is a plain reader-writer lock; a volume's content,
which no one synced and which is only a cache; and a published tree's data, synced before its rename
as a layer's is, which `StoreLocking.tla` models for layers and the store's crash test runs on ext4.
The bounds are small: three runners, one job each and a process crash, and two runners with a
machine's crash. It is not a proof beyond them.

Its runners' symmetry is sound: no expression names a runner (its `CHOOSE`s are over keys and dead
trees, which name none), and the counts agree. Without the symmetry `StoreEviction.cfg` has 3,109,886
states (5.58 times its 557,195; three runners, at most six), `-nested` 955,704 (5.57 times 171,460) and
`-crash` 7,379,839 (1.98 times 3,727,288; two runners).

**In SPIN.** `proofs/spin/StoreEvictionModel.pml` is the module in Promela, made as
`StoreLockingModel.pml` is ("The store's locking, in SPIN"), and `spin.sh` checks every
configuration with it. The module's sets of tuples are arrays by their one free coordinate: the
flocks by process and key (a process holds at most one on a key's files at a time), the dead trees
by id (a tree is renamed to a dead name once). Its `CHOOSE` over dead trees is TLC's least, which
orders records by their fields in the order the module first names them (key, stuck, synced, src,
id; TLC's own output shows it), and over keys the least by name. SPIN's states were TLC's without
the symmetry, plus one, while TLC ran:

| Configuration | TLC, no symmetry | SPIN |
|---|---|---|
| `StoreEviction.cfg` | 3,109,886 | 3,109,887 |
| `StoreEviction-crash.cfg` | 7,379,839 | 7,379,840 |
| `StoreEviction-nested.cfg` | 955,704 | 955,705 |
| `StoreEviction-liveness.cfg`, its safety | 11,743 | 11,744 |
| the nine mutants, `TypeOK` only | 3,075,380, 90, 483, 2,500, 333, 7,275, 695, 983,854, 2,208,722 | each one more |

and every mutant fails with the invariant its first line names. `AllEnd` holds under the module's
fairness, encoded as for `StoreLocking` (each runner's `Crash` the environment's, which stutters);
an eviction that never lets its locks go fails it with TLC (10,064 states) and SPIN alike, and SPIN
without the stutter misses it.

## The release pipeline, in TLA+

`tla/ReleasePipeline.tla` models how a merge into `main` becomes a tag and a deployment, at the
level of GitHub's runs and jobs, **as #408 has it** (with its 85dc4e8): `.github/checks-on-main`
read from the commit the job checked out, and `wait-for-checks.sh` failing at once on a check that
never started, once every workflow run on the commit has finished, leaving out the waiting
workflows' own runs. Until #408 merges, `main`'s own pipeline is the mutant
`ReleasePipeline-inline-list.cfg` (and has no fast fail at all, `-no-fast-fail.cfg`). It is checked
by the same `.github/scripts/spin.sh`, on its Promela port (below), in `store-model.yml`, which also
runs on changes to `version.yml`, `release.yml`, `next-version.sh`, `wait-for-checks.sh`,
`check-names.sh` and `.github/checks-on-main`. As for the store, SPIN explores every state of a
bounded instance; it is not a proof for every size.

**What is modelled**, and what it is in the workflows:

| In the model | In the workflows |
|---|---|
| `main`, a line of commits; `Merge` | the merge queue's merges; each may rename or add a check (as #405 renamed one), and `checks-on-main` changes with it (`check-names.sh` holds in the queue, so the names at a commit are the jobs it runs on a push: one function, `jobsOf`) |
| `wf[c]["A"]`, `wf[c]["B"]`; `CreateWf`, `FinishWf` | `ci.yml`'s and `proofs.yml`'s push runs on a commit: created, or never (`lost`: GitHub did not start it), then passing or failing. A run's jobs end together; "t" stands for the checks no merge renames, "old"/"new" for the one renamed |
| `wf[c]["C"]` (`OtherWf`) | a run on the commit that reports none of the checks: `codeql.yml`'s and `scorecard.yml`'s push runs, or a scheduled run made at the commit (`analysis.yml`'s, jobs of up to 75 minutes). The fast fail waits for it too. One is enough: the script only counts them |
| `Create`, `StartPending`, `InGroup` | a scheduled or dispatched `version` run, made from `main` as it is (its `head_sha` and the `version.yml` it runs), entering `concurrency: group: version`, `cancel-in-progress: false` |
| `Check` | the `check` job, `next-version.sh` on `main`: nothing merged since the last tag, nothing to do |
| `Approve`, `ApprovalTimeout` | the `tag` job's `environment: prod`: approved late or never (unfair); with no approval the run fails when the environment's wait runs out |
| `Approve`'s read of `main`; `list` | the tag job's checkout of `main` and `next-version.sh` again; the names it will wait for: `checks-on-main` at that commit (#408), or the run's own `version.yml` (before #408, `ListFromCommit = FALSE`) |
| `Poll`, `Outcome`, `CanPoll`, `ScriptSeesDone` | one poll of `wait-for-checks.sh`: a failed check fails at once, all passed goes on, a check that never started fails once `open == 0 && total > 0` over `actions/runs?head_sha=` without `version.yml`'s and `release.yml`'s runs (`RunsCounted = "others"`) and the grace has passed, the deadline fails the rest. `el` counts polls (`WaitTicks` is `WAIT_MINUTES`, `Grace` is `GRACE_SECONDS`) |
| `Push` | `Commit and tag` and `Push`: the release commit on the commit checked out, `git push --atomic HEAD:main refs/tags/$TAG`, refused whole when `main` moved |
| `rel[i]`, `Build` | `release.yml` on the tag: Binaries, Image and Image (publish), one step (a failure of any is the same to the deploy job); Binaries (check) is skipped on a tag |
| `DeployStart`, `DeployPoll` | the deploy job's `if:` (explicit results; `DeployIfExplicit = FALSE` is v0.14.0's implicit `success()`), then `wait-for-checks.sh` on the tag commit with `checks-on-main` read from the tag, then the deployment recorded |

The fast fail leaves out the runs of `version.yml` and `release.yml` because they are the ones
that wait. The job running the script is in one of them, open while it waits. A `version` run's
`head_sha` is `main` when GitHub made it, so it is on the commit its tag job checks out whenever
nothing merged in between, the usual case. `release.yml`'s run is always on the tag commit. A
pending `version` run made at the commit is open too. Counting them, as the script did before
85dc4e8 (`ReleasePipeline-own-run.cfg`), the fast fail never fired in the deploy job, and in the
tag job only when a merge came between the run's creation and the approval. What the waits wait
for comes from the other workflows; the release run's own Binaries and Image are done before its
deploy job starts.

GitHub's concurrency is taken from [Control the concurrency of workflows and
jobs](https://docs.github.com/en/actions/how-tos/write-workflows/choose-when-workflows-run/control-workflow-concurrency):
at most one run in progress in the group and, with the default `queue: single`, at most one
pending; a run queued while one is in progress is pending, and a pending one already there is
cancelled; with `cancel-in-progress: false` the one in progress is kept. The page does not say
whether a run whose job waits for an environment's approval is in progress. The model takes it
so (it has started; `ApprovalHoldsGroup = TRUE`), and checks the weaker reading too
(`ReleasePipeline-approval-outside.cfg`: a newer run starts beside it).

**What is checked**:

| Property | Says |
|---|---|
| `TagChecked` | no tag unless every check in `checks-on-main` succeeded on the commit the release commit goes on (the release commit adds only the version and the changelog; its own checks are the deploy's) |
| `DeployChecked` | no deployment unless the tag commit's checks and the release's own jobs passed |
| `OneTagJob` | never two tag jobs (approved, waiting or pushing) at once |
| `TagOnMain` | a tag is always on `main`'s history |
| `FreshList` | the tag job waits for the names current at the commit it checked out, never a stale list |
| `Includes` | the release includes every merge on `main` when its tag job read it |
| `WaitBounded` | a wait ends within `WAIT_MINUTES`, and a failure names its reason |
| `FastFail` | once every run on the commit but the waiting workflows' has finished, a check that never started ends the wait at the first poll past the grace, not at the deadline, in the tag job and in the deploy job |
| `FastFailOnChecks` | sooner: once the runs that report the checks (`ci`'s, `proofs`') have finished, whatever else runs. Does not hold, by design (below) |
| `TagJobEnds` | an approved tag job ends: it tags, or fails naming a reason (weak fairness of GitHub's and the jobs' steps) |
| `DeployEnds` | a release that tagged deploys, or fails where it shows (a job failed) |

**Bounds and results** (cowbird, 12 threads, `-Xmx8g`, 2026-11-07): `WaitTicks = 2`, `Grace = 1`,
`MaxRenames = 1` everywhere. The safety configurations are checked under `LiveView` (below); the
states without it are the model's own.

| Configuration | Merges | Version runs | Push runs | Lost runs | Failures | Checks | Distinct states | Without the view | Depth | Time |
|---|---|---|---|---|---|---|---|---|---|---|
| `ReleasePipeline.cfg` | 1 | 3 (one in progress, one pending, one replacing it) | ci, proofs, other | 1 | 1 | safety, `FastFail` | 156,279 | 2,002,482 | 30 | 6 s |
| `ReleasePipeline-merges.cfg` | 2 (one may come while a tag job waits) | 2 | ci, proofs | 0 | 0 | safety (`FastFail` trivially: no check goes missing) | 59,935 | 1,474,773 | 39 | 4 s |
| `ReleasePipeline-liveness.cfg` | 1 | 2 | ci, proofs, other | 1 | 1 | safety, `FastFail`, `TagJobEnds` | 373,471 | (no view) | 33 | 37 s |
| `ReleasePipeline-liveness-deploy.cfg` | the same | | | | | safety, `FastFail`, `DeployEnds` | 373,471 | (no view) | 33 | 41 s |
| `ReleasePipeline-approval-outside.cfg` | 1 | 2 | ci, proofs, other | 1 | 1 | safety but `OneTagJob`, under the weaker reading of the concurrency docs | 105,604 | 1,445,110 | 29 | 4 s |
| the mutants and the finding | | | | | | to the first violation | under 20,000 each, `-v0.14.0` 234,337 (a liveness search, no view) | | | seconds, `-v0.14.0` 24 s |

**The view** (`VIEW LiveView`, in every configuration without a temporal property): TLC takes two
states as one when their views are equal, so a view is sound when it keeps everything any action or
property will still read. `LiveView` is the state without what no action and no invariant reads
again: a run's `at` (its `head_sha`, read only by `Approve` without `ListFromCommit` and by the count
of `RunsCounted = "all"`, so kept in those mutants); a wait's `el` once it has ended (a run never
waits again, and only `WaitBounded`'s `el <= WaitTicks` is kept); a failure's `why` but for whether
it is empty (all `WaitBounded` reads); and the checkout, the list and the `main` seen by a run that
is not in its tag job and has no tag (`Approve` writes them before they are read again;
`TagChecked`, `Includes` and `FreshList` read them only while it waits, pushes or has tagged). The
module says which action reads each. Every state the model reaches has one view in the run, the
invariants are functions of the view, and two states with one view have successors with one view
each, so the run sees what the model has; it has 8 to 25 times fewer states. Every action TLC
takes without the view it takes with it, and every expression it evaluates without it it evaluates
with it (`-coverage`, in the three configurations); in `-merges` a pending run's start
(`StartPending`) finds no state of its own any more, as the run it starts is one created when the
group was free, but for its `at`. Every mutant still fails with its property under the view. A bug in a field the view leaves out is still found: `Approve` reading the list
from `at` whatever `ListFromCommit` says, in `ReleasePipeline.cfg`, fails `FreshList` with the view
(5,907 states) as without it (1,048). Liveness has no view (TLC's reduction of it is unsound for
temporal properties), and is in two configurations, one property each: `TagJobEnds` and
`DeployEnds` together took 1 min 8 s, each alone half of it, as TLC checks each property's tableau
branches (two each, four together) beside every state, and the two run in different CI parts.

A merge before the first run is needed for it to have anything to release, so the one-merge
configurations cover a rename between a run's creation and its wait, and `-merges` one while a tag
job waits (`main` moved: the push refused). Two merges with two runs, a lost run and a failure
were stopped unfinished at 9 million states (3 minutes, no error, without the third push run) and
are left out of CI; a third version run is what gives the cancellation of a pending run, and two
runs what gives two releases. TLC reaches the fast fail in both waits under these bounds (in the
tag job on the commit its run was made at, and in the deploy job), which it did not before 85dc4e8.

**Mutants and the finding**, each of which SPIN must reject with the property its first line names
(`spin.sh` fails if it does not; the state counts below are TLC's, from when it checked them):

- `ReleasePipeline-own-run.cfg`, `wait-for-checks.sh` as #408 had it before 85dc4e8, counting
  every run on the commit, the waiting job's own among them (`RunsCounted = "all"`): `FastFail`,
  in 12 states. This model found it: a merge; a scheduled run made at it; the commit's `ci` run
  created and passed, its `proofs` run never created, the other run passed; the check job finds
  something to release; the approval; the tag job checks out the commit its run was made at; a poll
  inside the grace; the next finds `proofs`' check missing and every other run finished but its own,
  and goes on to the deadline.
- `ReleasePipeline-no-fast-fail.cfg`, `wait-for-checks.sh` as before #408: a check that never
  started holds the wait to its deadline. `FastFail`.
- `ReleasePipeline-inline-list.cfg`, the names inline in `version.yml` as before #408 (the run's own
  file, from `main` when the run was made): a rename merged before the approval is waited for under
  its old name. `FreshList`, in 6 states.
- `ReleasePipeline-v0.14.0.cfg`, the deploy job's `if:` as v0.14.0 had it, the implicit
  `success()`: Binaries (check) is skipped on a tag, so the deploy is skipped and the release ends
  green, never deployed and failing nowhere. `DeployEnds`.
- `ReleasePipeline-non-atomic.cfg`, the push without `--atomic`: when `main` moved since the
  checkout, its update is refused and the tag goes, on a commit off `main`. `TagOnMain`.
- `ReleasePipeline-other-wf.cfg`, a finding about the design rather than a bug: `FastFailOnChecks`,
  in 11 states. The fast fail waits for every run but the waiting workflows', so a run that reports
  no check holds it after `ci`'s and `proofs`' have finished: the trace is the one above with the
  other run still queued at the poll past the grace, and the wait goes on. Such a run ends (CodeQL's
  job within 30 minutes, scorecard's 15), so the cost is a later fast fail, and the deadline when a
  scheduled `analysis.yml` run made at the commit runs longer than the wait. Counting only `ci.yml`'s
  and `proofs.yml`' runs instead would have it, but would need the list of producing workflows kept
  in step, and would see no run at all when both were lost. If the script changes to that, this
  configuration fails CI and goes.

Under the weaker reading of the concurrency docs, two tag jobs can run at once, and everything else
still holds: the atomic push, not the group, keeps a tag on `main` and checked (the second push is
refused, or the second tag job finds nothing to release).

**In SPIN.** `proofs/spin/ReleasePipelineModel.pml` is the module in Promela, made as
`StoreLockingModel.pml` is ("The store's locking, in SPIN"), and `spin.sh` checks every
configuration with it. It has no view: SPIN explores the model's own states, 8 to 25 times as many
as TLC under `LiveView`, in seconds, so the view's soundness (above) is no longer something the
check relies on, and each count was TLC's without the view, plus one, while TLC ran. The processes follow `Spec`'s
fairness: GitHub (every `CreateWf` and `FinishWf`, one weakly fair action) is one process, each
run's `Job(i)` one, and the steps that are not fair (`Merge`, `Create`, `Approve`) are the
environment's, which stutters when built for liveness; so SPIN's weak fairness of processes is
`WF_vars(GitHub) /\ \A i : WF_vars(Job(i))`.

| Configuration | TLC, no view | SPIN |
|---|---|---|
| `ReleasePipeline.cfg` | 2,002,482 | 2,002,483 |
| `ReleasePipeline-merges.cfg` | 1,474,773 | 1,474,774 |
| `ReleasePipeline-approval-outside.cfg` | 1,445,110 | 1,445,111 |
| `ReleasePipeline-liveness.cfg`, `-liveness-deploy.cfg`, their safety | 373,471 | 373,472 |
| `ReleasePipeline-v0.14.0.cfg`, its safety | 234,337 | 234,338 |
| `-inline-list`, `-no-fast-fail`, `-non-atomic`, `-own-run` and the finding `-other-wf`, `TypeOK` only | 1,762,794, 1,994,742, 2,247,573, 1,996,236, 2,002,482 | each one more |

Every mutant and the finding fail with the property their first line names, `-v0.14.0`
`DeployEnds` with an acceptance cycle of its claim, and `TagJobEnds` and `DeployEnds` hold.

**Not modelled**: GitHub's own bugs (a check run reported wrong, a lost approval, an API that
lies rather than fails: a failed request counts as a poll with nothing found, which the model's
"not yet" covers, and the fast fail's failed request counts as a run still open); runner
availability and queueing (a job that never gets a runner is a check still queued, which the
deadline covers); more than 100 runs on a commit (the query reads one page); `skip_main_checks` (a
dispatch that tags without the wait, on purpose); re-runs of a failed check (the wait has failed by
then; the README says run `version` again); the bump `next-version.sh` computes (only whether there
is one); the deploy agent on razorbill and its report; `release.yml` by hand (a rebuild); jobs' own
`timeout-minutes` beyond the wait's (45 against 30 and 40); and real time: the grace is an
assumption that GitHub creates a push's runs within `GRACE_SECONDS` (`CanPoll`), and a run that is
created later than that is a lost one to the model.
