# The native store's models, in SPIN

Audience: whoever changes the native store's locking, deferred sync or eviction, or doubts them.

`spin/` holds three Promela models of the native store, checked with SPIN 6.5.2: its locking
(`StoreLockingModel.pml`), its deferred sync (`StoreDeferredModel.pml`) and its eviction
(`StoreEvictionModel.pml`). Each action names the code it stands for, by function, in the comment
above it. `spin/cfg/` holds their configurations and mutants. The sections below say what each
model covers, what it checks, what it found, and what it leaves out.

```
.github/scripts/test/spin.sh   # every model's configurations and mutants, side by side on the cores
                          # (SPIN_JOBS=N fixes how many at once); about 65 s on a 12-thread laptop
```

CI runs it (`store-model.yml`) on pull requests and pushes that touch `runner/src/native/Store.zig`,
`Backend.zig`, `layers.zig`, `evict.zig`, `volumes.zig`, `oci/Store.zig` or the models, and weekly.
The pre-push hook runs it when the models or their scripts change. It is not a proof: SPIN explores
every state of a bounded instance, and the bounds are below.

The models were written first in TLA+ and checked with TLC, then ported to Promela action for
action; SPIN reached exactly TLC's states, plus its own first state, in every configuration and
mutant, and the TLA+ modules went once SPIN alone checked them. Those modules, TLC's counts and
times, and the study of the runners' symmetry are in git history
(`git show 9394a58e:proofs/README.md`, and `proofs/tla/` at the same commit).

## Keeping a model in step

- **Configurations.** `spin/cfg/<Model>*.cfg` (TLC's format, kept as the source) are the
  configurations. `spin/cfg.py` writes each `spin/<Model>*.pml` from the `.cfg` of the same name
  (constants as `#define`s, the invariants and temporal properties it lists, the "must fail" line),
  and `spin.sh` fails when one is stale, missing or left over. A new mutant is a new `.cfg`, then
  `cfg.py`.
- **Counts.** Each configuration that must hold says how many states SPIN must find
  (`spin-states:`). A change to a model changes its count, and the new count goes into the `.cfg`
  with the reason: a count that moves when the model was not meant to change means the Promela did.
- **Mutants.** Each is the code with one guard taken away, and says in its first line which
  property it must fail. `spin.sh` fails if it does not, so a model that could no longer see a
  broken protocol fails CI.
- **Encoding.** A model's sets are bit masks, its strings numbers, and each action one step: a
  `d_step`, or for a choice an `atomic` that chooses and then does the rest in one `d_step`.
  Nothing else is in SPIN's state; each model's header says how its values are encoded.

## The store's locking

The native step cache treats a store operation as one step on whole entries, in any order: a
publish is one rename of a complete entry, an eviction one entry removed, a reader takes an entry
whole or misses, and which of two racing writers wins does not matter. Those are hypotheses about
the system calls under it, with several runners sharing one store and any of them dying between any
two calls. `StoreLockingModel.pml` models that layer, and what it shows is what lets the cache treat
entries as whole.

**What is modelled:**

- `Store.lockKey`: `keys/<key>.lock` made if missing, `LOCK_EX | LOCK_NB`, polled, the lock kept
  only on the inode the path names now (`sameFile`), a step's wait ended by a cancel. A file
  `collect` deleted and a runner made again is a new inode.
- `Store.open`: the entry's lock opened, `LOCK_SH` (blocking: it waits out an eviction), the path
  checked again, the entry read (`readEntry`); a broken one closed and evicted by name, and
  `error.Invalid` (the step runs uncached) when another job holds it.
- `Store.publishTimed`: `layers/.tmp-<key>-<n>` made, the record written, the lock made and held
  shared, the upper renamed in, the tree written back, the meta written, everything fsynced,
  `renameat2(RENAME_NOREPLACE)`, and its `errdefer`. A sync may fail, and the publish then fails.
- `Store.syncLayers` at the end of a job that published a step's layer: until then a crash may lose
  a rename, and the entry is a `.tmp-` again. A build layer's rename is not synced: a miss, not a
  fault.
- `Store.checkOncePerBoot`: the first job of a boot checks every entry's tree against its meta
  under `gc.lock`, evicts one that differs, and writes the mark; the other jobs wait for it.
- `Store.evict` (the lock by name, `LOCK_EX | LOCK_NB`, `sameFile`, renamed to `.dead-<n>`, removed
  under the lock), `Store.collect` (`.dead-` removed, `.tmp-` only when its key's lock is free, an
  entry that does not look whole evicted, past the cap any entry no job holds) and `removeTree` as
  `std.Io.Dir.deleteTree` does it, one entry at a time in any order.
- The callers: `Backend.claimKey` and `publishTop`, the job's end, and `layers.zig` (a Dockerfile
  build's layer).
- Flocks per open file description, not per process.
- A process crash between any two actions, a machine crash (the data no one synced lost, the worst
  case for a reader; any unsynced rename lost; other metadata kept in order, as a journal keeps it),
  and a hand changing a published entry's record without changing its length.

**What is checked:**

| Property | Says |
|---|---|
| `NoBadRead` | a job never takes an entry that is not published, every file there, its tree whole |
| `HeldIntact` | an entry a job holds stays published and whole until the job lets go |
| `KeyMutex` | at most one process runs a step's key at a time |
| `NoWrongValid` | in no state, after any crash, is there an entry `readEntry` would accept whose tree is not whole |
| `NoLostUpper` | a step's upper is never deleted under it by another process |
| `OnePub` | one entry per key |
| `NoBuildLost` | a build that built its layer gets one: its own published, or the one another builder stored |
| `NoLostPublish` | a crash loses no rename of a step's layer whose job had finished (`syncLayers`) |
| `OldGoes` | an entry an older format left is gone once the jobs have ended |
| `WaitEnds` | a claim waiting on its key's lock gets it, is cancelled, or its process dies |
| `AllEnd` | every job ends, so no blocking flock waits for ever |

**Mutants:**

| Configuration | The guard taken away | Fails |
|---|---|---|
| `-unlocked-build` | `layers.zig`'s publish without the key's lock, as it was | `NoWrongValid` |
| `-unchecked-evict` | `Store.evict` without `sameFile` after its lock, as it was | `HeldIntact` |
| `-no-sync` | `publishTimed` without its sync | `NoWrongValid` |
| `-sync-ignored` | `publishTimed` going on after a sync failed | `NoWrongValid` |
| `-no-dir-sync` | a job's end without `syncLayers` | `NoLostPublish` |
| `-no-boot-check` | `-boot-check` without `checkOncePerBoot` | `NoBadRead` |
| `-publish-first` | a build publishing before it looks its key up, as #299 had it | `NoBuildLost` |
| `-evict-keeps-lock` | `Store.evict` without its deferred close | `AllEnd` |

**Bounds** (the processes run one job each; a job's steps pick their keys freely):

| Configuration | Runners | Keys | Steps a job | Process crashes | Machine crashes | Hand's changes | Sync errors | Checks |
|---|---|---|---|---|---|---|---|---|
| `StoreLocking.cfg` | 3 | a step's, a build's | 1 | 1 | 0 | 0 | 0 | safety |
| `-crash` | 2 | a step's | 1, and 1 after the crash | 1 | 1 | 1 | 0 | safety |
| `-faults` | 2 | a step's, a build's, an older format's | 2 | 1 | 0 | 1 | 1 | safety |
| `-boot-check` | 2 | a step's | 1, and 1 after the crash | 0 | 1 | 0 | 0 | that the boot check keeps a job from a lost tree, the publish's sync off |
| `-liveness` | 2 | a step's, a build's | 1 | 1 | 0 | 1 | 0 | safety and liveness |

One step key is enough: keys share nothing but `collect` and `gc.lock`, so a second adds
interleavings, not cases. The build key is there for `layers.zig`'s path. Everything at once would
be too large for CI (over 30 million states), so `-crash` has the machine's crash with one key and
one step, and `-faults` the two steps, the build key, a sync error and an older format's entry.

**What it found**, each fixed with a test that fails without the fix:

1. *A build layer's publish without its key's lock* (16 states): `collect` took the builder's
   `.tmp-` entry for a dead runner's and deleted its lock file, so the entry was published without
   one and could be evicted from under the builder, or published with a half-deleted tree. Fixed by
   taking the key's lock around `layers.Store.publish`. Test: "a layer is published under its key's
   lock" (layers.zig).
2. *An eviction that renamed away the wrong entry* (48 states): `Store.evict` locked an old,
   unlinked lock file and renamed the new entry another runner had published since. Fixed:
   `Store.evictOpened` checks `sameFile` after the lock. Test: "an eviction whose entry went
   meanwhile leaves the one published since" (Store.zig).
3. *A build that lost its layer* (found by `store_stress.zig`, then modelled): publishing first and
   looking up only after a refused rename let `collect` evict the other builder's layer in between.
   Fixed by `BuildLooksUpFirst`: under the key's lock, look up first.

It also showed that an older format's entry does not age out under the cap: `collect` finds it not
whole, so an upgrade across a format bump empties `layers/` at its first job's end (`OldGoes`).

**Liveness.** The fairness is weak fairness of each runner's own steps; nothing forces a crash or
the hand's change. A runner's process has its own steps and nothing else (its crash is the
environment's), so SPIN's weak fairness of processes (`pan -f`) is that fairness. Built with
`LIVENESS`, the environment can also take a step that changes nothing, in any state, so SPIN's
fairness never forces it to crash a waiting runner. `spin.sh` checks each property alone
(`pan -a -f -N <property>`). The fairness is no stronger than intended: `-evict-keeps-lock` must
fail `AllEnd`, and without the stutter SPIN would find no error in it.

**What it does not model**: the keys' meaning and the record's content; a step's parent being in
the store; the bytes a meta counts; the LRU order and the byte cap (any entry may go);
`layerDigest`'s file; the rootfs, the provisioning store (`oci/Store.zig`) and flattening; a hand
deleting an entry's lock file (the store is the runner's alone, `Store.prepare`); readdir returning
an entry twice; what a publish's order among its own files buys (nothing of a `.tmp-` is visible;
the disk's side is `.github/scripts/test/store-crash.sh`, on a real ext4); and more runners, keys or
steps than the bounds.

## The deferred sync

`StoreLockingModel.pml` models a publish that is durable when it is renamed in.
`StoreDeferredModel.pml` models the one that is not: a publish renamed in with a meta that says
`pending` and names the boot, made durable by the job's next publish (the data's sync through the
job's descriptor, the durable meta renamed over it, its directory's fsync), and the last by the
job's end, after its result was reported. A machine crash keeps the synced data and the committed
meta, and may lose a rename no directory sync covered. Within a boot a pending layer's write-back
may fail (`WbLoss`); the writer's settle then fails and poisons the layer whoever holds it
(`PoisonOnFail`). A runner may be killed, and reader jobs hold what they open. Only the publishing
job takes its own pending layer (`OwnerOnly`); `collect` evicts one nobody owns or holds.

The jobs' ends may share one `syncfs` (#521, `Store.settleEnd`): an end joins the batch being
gathered (`JoinBatch`), the batch's `syncfs` begins (`BatchStart`, one at a time) and ends
(`BatchEnd`), failing if any layer of the batch lost its data, and then every job of the batch
poisons its layer; on success each job commits its own durable meta. The model's `syncfs` reports
what each job's own descriptor would, which is what `Store.end_batch`'s rule gives.

| Property | Says |
|---|---|
| `NoWrongValid` | no other job's lookup takes a layer whose tree is not whole, no reader holds one, and nothing durable has a broken tree |
| `NoLostPublish` | a layer of a job whose end has finished survives a crash, unless a failed sync evicted or poisoned it |
| `MarkedHasData` | a layer marked durable has its data |

`StoreDeferred.cfg` (two runners, a reader, two layers a job, a machine crash, a killed runner, a
failed sync, the shared settle on) holds, and so do `-owner-only` (`PoisonOnFail` off: the
ownership rule is enough alone) and `-unbatched` (each end syncing alone, as with
`RUNNER_NATIVE_SETTLE_WINDOW_MS=0`). Mutants: `-trust-pending` (any job takes a pending layer, no
boot check), `-mark-first` (the durable mark before the data's sync), `-no-poison`,
`-shared-pending` and `-batch-mark-first` (a batched end marking before the batch's `syncfs`) must
fail `NoWrongValid`; `-no-end-sync` (an end that leaves its last layer pending) must fail
`NoLostPublish`.

## Eviction beside the layers

`StoreEvictionModel.pml` is the protocol of `runner/src/native/evict.zig` and what it shares with
`volumes.open`, `oci.Store.hold` and `ensure`: entries whose lock is beside them (`<dir>.lock`),
held shared by a job while it uses the path, which an eviction removes, so whoever takes one must
check it is still the file the path names. A volume is made in place, a tree aside and renamed in.
One volume can be inside another's directory (`<key>` and `<key>/runner`), whose lock file then
goes with the outer one's rename and sits where a job can write: the job holding the outer volume
may leave anything at that name (`Plant`, the `-nested` configuration). A dead tree may fail to go.

| Property | Says |
|---|---|
| `HeldWhole` | what a job holds is what the path names, and nothing of it was deleted, until the job ends |
| `NamedWhole` | no name ever names a tree something was deleted from, whatever crashes |
| `OneMaker` | two jobs do not make one tree at once |
| `NotPinned` | nothing a job leaves at the inner lock's name keeps a volume from going |
| `PassGoesOn` | a dead tree that will not go ends no pass |
| `LocksExclude` | flocks as the kernel gives them, the model's own check |
| `AllEnd` | every job ends |

Mutants: `-no-recheck` (no `sameFile` after a job's lock), `-no-down-check` (`ensure` taking what
it made to be there once exclusive became shared, which `flock` does not do atomically), `-no-lock`
(an eviction by age alone) and `-no-inner-lock` must fail `HeldWhole`; `-delete-first`,
`-no-rename-sync` and `-area-sync` (a later pass syncing only the area's directory) must fail
`NamedWhole`; `-planted` (stopping at what a job left at the inner lock's name) `NotPinned`; and
`-stuck-stops` (a pass that ends at a dead tree it cannot remove) `PassGoesOn`. `AllEnd` holds
under the same fairness as the locking model's.

**What it found** (`-crash`, 24 states): a runner renames a tree to `.dead-<n>` and dies before it
syncs the rename; another runner's pass starts deleting the dead tree; a machine crash keeps the
deletes and loses the rename, and the name comes back on a tree half gone. ext4's journal order
rules it out; nothing else did. `removeDead` now syncs the filesystem before it deletes anything
there. Syncing the area's directory alone, the first fix, was not enough: a volume's rename has
another source directory (25 states).

**What it does not model**: how `removeSome` goes through a dead tree (its descriptors and `.cut-`
names are the code's and its tests'); time; sizes, the caps and the order of eviction (any entry
may go); the blobs, whose lock is a plain reader-writer lock; a volume's content, which is only a
cache; and a published tree's data, synced before its rename as a layer's is, which the locking
model covers. The bounds are three runners, one job each and a process crash, and two runners with
a machine's crash.
