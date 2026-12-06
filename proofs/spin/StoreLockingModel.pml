/*
 * The native layer store's locking protocol at the level of system calls
 * (runner/src/native/Store.zig, its callers in Backend.zig and layers.zig; docs/native-backend.md,
 * P2). The step cache's design treats a store operation as one step on whole entries; this model
 * is what lets it: the flocks, the temporary and dead names, the renames, the half-removed trees
 * and the processes that die between any two system calls. SPIN checks it (proofs/README.md, "The
 * store's locking").
 *
 * Several runner processes share one store. Each runs one job of `Steps` steps; a step is either a
 * cached `run:` step (a key in StepKeys: the key's flock while it runs, Backend.claimKey and
 * publishTop) or a Dockerfile build layer (a key in BuildKeys: layers.zig, which publishes the
 * same way but runs nothing under the key's lock). At the job's end the process lets go of its
 * layers and collects (Store.collect). Any process may die between any two of its actions (the
 * kernel releases its flocks; its files stay), and the machine may die (every process, the data no
 * one synced and the renames no one synced); the jobs after that are the first of a boot
 * (Store.checkOncePerBoot).
 *
 * Every action names the code it stands for by function, as line numbers do not last. Paths are
 * relative to runner/src/native/.
 *
 * It was written first as a TLA+ module, StoreLocking.tla, and ported here action for action; the
 * module went once SPIN alone checked it (git show 9394a58e:proofs/tla/StoreLocking.tla). "The
 * module" below means this model as that module defined it: its actions, constants and fairness.
 * Each action is one atomic step of SPIN's, under the action's name, with what it stands for in
 * the code in the comment above it.
 *
 * A configuration (StoreLocking*.pml, written from the .cfg of the same name by cfg.py) defines
 * the constants and the invariants it checks, then includes this file:
 *   NP NS MAXCRASH MC MAXCORR MAXWERR      |Procs|, Steps, MaxCrashes, MachineCrashes,
 *                                          MaxCorrupts, MaxWriteErrors
 *   NSK NBK                                |StepKeys|, |BuildKeys|
 *   OLDENTRY BUILDHOLDS SYNCBEFORE HEEDSYNC SYNCLAYERS CHECKBOOT EVRECHECK LOOKUPFIRST EVUNLOCK
 *                                          the module's Boolean constants, 0 or 1, in its order
 *   CHK_<Invariant>                        one for each invariant the .cfg lists
 *   LTL_<Property>                         one for each temporal property it lists
 * and spin.sh defines LIVENESS when it checks those (spin -DLIVENESS).
 *
 * The module's values, encoded:
 *   Procs      0 .. NP-1; runner q is SPIN's process q+1. Keys are 0 .. NK-1, the step keys first,
 *              and OldKey is NK. CHOOSE k \in Keys : TRUE (Idle's and NoEntry's key) is key 0.
 *   Ids        a directory <<q, i, e>> is an index: q*NS + i-1 when e = 0, NP*NS + q*MC + e-1
 *              when e > 0, and OldId is the last, ND-1. NoDir is NODIR. A set of Ids is a bit
 *              mask. A descriptor Fd(q) = <<q, step, life>> is the directory's index, so sh[x] is
 *              a mask of indices too.
 *   ex[x], gc  sets of Procs: bit masks.
 *   kfd        <<k, g>> is (kfk, kfg) with g >= 1; NoFd is (0, 0).
 *   strings    pc, a directory's name, mode and evRet are the numbers #defined below.
 *   st, dirs   arrays of records with the module's fields, no others.
 *   CHOOSE     over Pub(k) (one member at most, OnePub) and over ktodo: the least index.
 *
 * Atomicity. An action is a `d_step` (one transition, run as straight C), or, where it chooses,
 * an `atomic` that chooses first and then does the rest in one `d_step`. A choice the module
 * makes with \/ or \E is an option of its own where it is small (LkFlock, Run, PbBack, PbSync,
 * StepEnd's key, Rt), and otherwise is made into the state variables cd, cm, cb and ck0 .. ck3 before
 * the d_step (GcNext and BcNext's directory, MachineCrash's lost renames, Corrupt's entry, Init's
 * keys). Those are 0 in every state SPIN stores: the d_step that ends a step sets them to 0
 * (check()). Every other temporary is `hidden`, outside the state, and is set and read within
 * one d_step. (SPIN does not restore a hidden variable when its search backs up inside an
 * `atomic`, so a choice must not be kept in one.) SPIN's states are then the module's states and
 * one more, SPIN's first, before init has run.
 *
 * A process's loop is one `atomic`: an `if` whose options are the actions, then check() once, in
 * a d_step of its own. The states inside an atomic are not stored, so this is the states of a
 * check() at the end of every action, and check()'s code is in pan.c once a process rather than
 * once an action: a fifth of the code, and gcc compiles it in a fifth of the time.
 */

#define NK (NSK + NBK)
/* The entry an older store_format left: every key holds the format, so no job's key finds it, and
 * to collect it is not whole (Meta.parse refuses the format), whichever bump left it (#317 the
 * last). */
#define OLDKEY NK
#define ND (NP * NS + NP * MC + 1)
#define OLDID (ND - 1)
#define NODIR 15
#define DIVMC (MC > 0 -> MC : 1)

/* An id's runner (NP for OldId), step and epoch; ID is the inverse. */
#define PROCOF(x) ((x) < NP * NS -> (x) / NS : ((x) < NP * NS + NP * MC -> ((x) - NP * NS) / DIVMC : NP))
#define STEPOF(x) ((x) < NP * NS -> (x) % NS + 1 : 1)
#define LIFEOF(x) ((x) < NP * NS -> 0 : ((x) < NP * NS + NP * MC -> ((x) - NP * NS) % DIVMC + 1 : 0))
/* A layers/ directory, by who made it: in one life of the machine (an epoch, one more for each
 * crash) process p's step i builds at most one entry (publishTimed's `.tmp-<key>-<random>`), so
 * <<p, i, e>> names a directory for its whole life, whatever it is renamed to. A job after a crash
 * has one step: it is there to see what the crash left. */
#define ID(q, i, e) ((e) == 0 -> (q) * NS + (i) - 1 : NP * NS + (q) * MC + (e) - 1)
/* The ids whose runner is q: Others(q, s) is s & ~PMASK(q). */
#define PMASK(q) ((((1 << NS) - 1) << ((q) * NS)) | (((1 << MC) - 1) << (NP * NS + (q) * MC)))
#define BIT(x) (1 << (x))
#define HAS(s, x) (((s) >> (x)) & 1)

/* pc */
#define START 0
#define LK_CREATE 1
#define LK_FLOCK 2
#define LK_SAME 3
#define OP_FILE 4
#define OP_FLOCK 5
#define OP_SAME 6
#define OP_READ 7
#define RUN 8
#define PB_MKDIR 9
#define PB_WRITE 10
#define PB_LOCK 11
#define PB_MOVE 12
#define PB_BACK 13
#define PB_META 14
#define PB_SYNC 15
#define PB_RENAME 16
#define PB_FAIL 17
#define STEP_END 18
#define END 19
#define END_SYNC 20
#define GC_LOCK 21
#define GC_NEXT 22
#define GC_UNLOCK 23
#define DK_NEXT 24
#define DK_DEL 25
#define BOOT 26
#define BC_NEXT 27
#define EV_OPEN 28
#define EV_FLOCK 29
#define EV_SAME 30
#define EV_RENAME 31
#define EV_DONE 32
#define RT 33
#define DONE 34
#define CRASHED 35

/* a directory's name, and rtOrig ("none" is N_NONE) */
#define N_NONE 0
#define N_TMP 1
#define N_PUB 2
#define N_DEAD 3
/* An entry's files (Store.zig's header): `meta`, the record (`log` and `fc`, checked together
 * against meta), the layer's `lock` and the tree `fs`. */
/* Parts */
#define META 1
#define REC 2
#define LOCK 4
#define FS 8
#define PARTS 15
/* mode */
#define M_STEP 0
#define M_BUILD 1
#define M_LOOKUP 2
#define M_RETRY 3
/* evRet */
#define R_OPEN 0
#define R_GC 1
#define R_BC 2

typedef Locals {
	unsigned pc : 6;
	unsigned step : 2;
	unsigned key : 2;
	unsigned mode : 2;
	unsigned after : 6;
	unsigned kfk : 2;
	byte kfg;
	bit klk;
	bit owns;
	bit keyed;
	unsigned opd : 4; /* od */
	bit moved;
	byte held;
	unsigned evk : 2;
	unsigned evd : 4;
	unsigned evRet : 2;
	unsigned rtd : 4;
	unsigned rtOrig : 2;
	unsigned rtRet : 6;
	byte todo;
	unsigned ktodo : 2;
	bit lost;
	bit werr;
	unsigned life : 2;
	byte pubd
};

/* `linked`: the rename that published it is on disk: a publish does not sync it, the job's end does
 * (syncLayers), and until then a crash may lose it, and the entry is a `.tmp-` again. */
typedef Dir {
	unsigned name : 2;
	unsigned key : 2;
	unsigned parts : 4;
	bit fsOk;
	bit recOk;
	bit synced;
	bit linked;
	bit old
};

/* The module's constants (the configuration's defines, above):
 *   Procs              the runner processes sharing the store
 *   StepKeys           keys of steps run under their key's lock (claimKey)
 *   BuildKeys          keys of Dockerfile build layers (layers.zig)
 *   Steps              steps per job
 *   MaxCrashes         process crashes, all told
 *   MachineCrashes     machine crashes (0 or 1); a job after one is the first of a boot
 *   MaxCorrupts        entries a hand changes behind the store's back
 *   MaxWriteErrors     syncs the disk fails during a publish
 *   OldEntry           the store starts with an entry an older store_format left
 *   BuildHoldsKeyLock  layers.zig takes the key's lock around its publish (the fix)
 *   SyncBeforePublish  publishTimed syncs the entry before the rename
 *   HeedSyncErrors     publishTimed fails when a sync fails (error.Sync)
 *   SyncLayersAtEnd    a job that published fsyncs layers/ at its end (syncLayers)
 *   CheckAfterBoot     the first job of a boot checks every tree (checkOncePerBoot)
 *   EvictRechecks      evict checks its lock is on the file the path names (the fix)
 *   BuildLooksUpFirst  layers.zig looks its key up under the key's lock before it publishes
 *   EvictUnlocks       evict's deferred close lets its exclusive lock go
 *
 * Its variables, declared here:
 *   st         each process's program counter and locals
 *   dirs       layers/: each directory's name, key, files and their state
 *   sh         the descriptors (Fd) holding each entry's lock file shared
 *   ex         ... and exclusively (at most one)
 *   kino       keys/<k>.lock: the generation of the file the path names, 0 for none
 *   kgen       the last generation made, so a file made again is a new inode
 *   gc         who holds gc.lock (collect, checkOncePerBoot)
 *   booted     the store's `boot` mark names this boot (checkOncePerBoot finished)
 *   badRead    ghost: a job took an entry that was not whole and right
 *   lostUpper  ghost: a step's upper was deleted under it
 *   promised   ghost: entries a job that ended had published */
Locals st[NP];
Dir dirs[ND];
byte sh[ND];
byte ex[ND];
byte kino[NK];
byte kgen[NK];
byte gc;
bit booted;
byte crashes, mcrashes, corrupts, werrors;
bit badRead, lostUpper;
byte promised;

/* A choice made before a step's d_step; 0 in every stored state. */
byte cd, cm, cb;
byte ck0, ck1, ck2, ck3;

/* Temporaries within one d_step: hidden, outside the state, but for SPIN's multi-core search,
 * which has no hidden variables (spin -DNOHIDDEN); check() sets them to 0 at the end of every
 * step, so the states are the same either way. */
#ifdef NOHIDDEN
#define HIDDEN
#else
#define HIDDEN hidden
#endif
HIDDEN byte ix, jx, dx, ky, hm, cn, nv, gv, gone, back;
/* Each checked invariant's value in the state just reached, so that SPIN's report of a failed
 * assertion names the invariant. */
HIDDEN byte TypeOK, NoBadRead, HeldIntact, KeyMutex, NoWrongValid, NoLostUpper, OnePub, NoBuildLost,
	NoLostPublish, OldGoes;

#define ME (_pid - 1)
#define S st[ME]
/* A flock belongs to an open file description, not to a process: a job holding a layer that opens
 * it again holds two locks, and closing one keeps the other. A process opens at most one lock file
 * per step, so <<p, step, life>> names the descriptor. */
#define MEID ID(ME, S.step, S.life) /* the directory this step publishes from */

/* x \in Pub(k) */
#define ISPUB(x, k) (dirs[x].name == N_PUB && dirs[x].key == (k))
/* No key lock inode is held by anyone. */
/* KFree(<<k, g>>) */
#define HOLDS(q, k, g) (NP > (q) && st[q].klk && st[q].kfk == (k) && st[q].kfg == (g))
#define KFREE(k, g) (!HOLDS(0, k, g) && !HOLDS(1, k, g) && !HOLDS(2, k, g) && !HOLDS(3, k, g))
/* readEntry passes: meta parses, this format's, the tree is a directory, the record's lengths and
 * sha256s are meta's. It does not look inside the tree. One check at one instant: a published entry
 * changes only under its lock taken exclusively, which excludes a reader holding it shared, so in
 * the protocol as fixed nothing changes during the read. */
#define VALIDATES(x) (dirs[x].name == N_PUB && (dirs[x].parts & (META | REC | FS)) == (META | REC | FS) && \
                      dirs[x].recOk && !dirs[x].old)
/* entryLooksWhole: meta, this format's, the tree, the lengths. The hand's change keeps lengths, so
 * only open's sha256 sees it. */
#define LOOKSWHOLE(x) ((dirs[x].parts & (META | REC | FS)) == (META | REC | FS) && !dirs[x].old)
/* treeAsCounted: meta parses and the tree takes the bytes it counted. */
#define ASCOUNTED(x) ((dirs[x].parts & (META | FS)) == (META | FS) && dirs[x].fsOk && !dirs[x].old)
/* What a job may use: published, every file there, the tree whole. */
#define INTACT(x) (dirs[x].name == N_PUB && dirs[x].parts == PARTS && dirs[x].fsOk)
#define ENDED(q) (NP <= (q) || st[q].pc == DONE || st[q].pc == CRASHED)
#define TERMINATED (ENDED(0) && ENDED(1) && ENDED(2) && ENDED(3))
/* readdir's order, fixed here (every interleaving with the other processes is still explored), as
 * the lister p sees it: by the step that made a directory, then its epoch, then p's own before the
 * other runners'; directories of two other runners alike in all three come in either order. An
 * order by the runners' names (a CHOOSE over the ids, which name them, as the model had it before)
 * tells the runners apart, and ProcSymmetry then leaves behaviours unexplored: with that CHOOSE,
 * StoreLocking-boot-check.cfg has 536,011 states without the symmetry and 205,674 with it, fewer
 * than the 268,006 orbits at least that two runners' symmetry leaves. With First the two counts are
 * 382,279 and 191,178: every orbit. */
#define RANK(q, x) ((STEPOF(x) * (MC + 1) + LIFEOF(x)) * 2 + (PROCOF(x) != (q) -> 1 : 0))
#define CORRUPTIBLE(x) (ND > (x) && dirs[x].name == N_PUB && dirs[x].recOk)
/* Begin(i, ...) ends the job: i past the job's steps. */
#define PASTSTEPS(i, e) ((i) > ((e) == 0 -> NS : 1))

/* dx := the least id in Pub(k), or NODIR. */
inline lowestPub(k) {
	dx = NODIR;
	for (ix : 0 .. ND - 1) {
		if
		:: dx == NODIR && ISPUB(ix, k) -> dx = ix
		:: else
		fi
	}
}

/* cm := First(ME, cm): the ids in cm of the least Rank. */
inline first() {
	jx = 255;
	for (ix : 0 .. ND - 1) {
		if
		:: HAS(cm, ix) && RANK(ME, ix) < jx -> jx = RANK(ME, ix)
		:: else
		fi
	}
	for (ix : 0 .. ND - 1) {
		if
		:: HAS(cm, ix) && RANK(ME, ix) != jx -> cm = cm & ~BIT(ix)
		:: else
		fi
	}
}

/* cd := any member of the nonempty mask cm (\E d \in cm), in an atomic; never blocks. */
inline pick() {
	cd = 0;
	do
	:: HAS(cm, cd) -> break
	:: HAS(cm, cd) && (cm >> (cd + 1)) != 0 -> cd++
	:: !HAS(cm, cd) -> cd++
	od
}

/* st[q] := Idle */
/* A process's locals. `kfd` is its open keys/<k>.lock (an inode, <<key, generation>>) and `klk`
 * whether it holds that inode's flock; `owns`, that it passed lockKey's check and is running the
 * key. `od` is open's lock file, `evd` evict's, `held` the job's layers (Backend.held), `pubd` the
 * steps' entries it published (Backend.published), `life` the epoch it runs in. */
inline idle(q) {
	st[q].pc = START; st[q].step = 1; st[q].key = 0; st[q].mode = M_STEP; st[q].after = OP_FILE;
	st[q].kfk = 0; st[q].kfg = 0; st[q].klk = 0; st[q].owns = 0; st[q].keyed = 0; st[q].opd = NODIR;
	st[q].moved = 0; st[q].held = 0; st[q].evk = 0; st[q].evd = NODIR; st[q].evRet = R_OPEN;
	st[q].rtd = NODIR; st[q].rtOrig = N_NONE; st[q].rtRet = START; st[q].todo = 0; st[q].ktodo = 0;
	st[q].lost = 0; st[q].werr = 0; st[q].life = 0; st[q].pubd = 0
}

/* st[q] := the member of Begin(nv, hm, cn, gv) with key k (the caller sets those four first, as
 * an inline's argument may not be a record's field). */
/* Step i begins, the job's layers `h` held: a cached step's key goes through claimKey, a build
 * layer's through layers.Store.get (open without the key's lock). After the last step, the job's
 * end. Choosing the key touches nothing shared, so it is folded into the step before (StepEnd) and
 * Init: fewer interleavings, the same behaviours. */
inline begin(q, k) {
	idle(q);
	st[q].step = nv; st[q].held = hm; st[q].life = cn; st[q].pubd = gv;
	if
	:: PASTSTEPS(nv, cn) -> st[q].pc = END
	:: else ->
		st[q].key = k;
		if
		:: (k) < NSK -> st[q].mode = M_STEP; st[q].pc = LK_CREATE
		:: else -> st[q].mode = M_BUILD; st[q].pc = OP_FILE
		fi;
		st[q].after = OP_FILE
	fi
}

/* open found nothing to replay. claimKey (`orelse return .{ .key = k, .lock = lock }`): the step
 * runs keyed. A build runs (dockerfile.build). Its lookup under the key's lock missing (`lookup`,
 * BuildLooksUpFirst): it publishes. Publishing first, a refused rename looks again (`retry`);
 * finding nothing, the build fails (`orelse return e`) though a layer was there a moment before:
 * `lost`. */
/* S := Missed(S) */
inline missed() {
	if
	:: S.mode == M_STEP -> S.pc = RUN; S.keyed = 1
	:: S.mode == M_BUILD -> S.pc = RUN
	:: S.mode == M_LOOKUP -> S.pc = PB_MKDIR
	:: S.mode == M_RETRY -> S.pc = STEP_END; S.lost = 1
	fi
}

/* open's error.Invalid: the entry is broken and another job holds it. claimKey: the key's lock let
 * go, the step runs uncached. A build's `try s.store.open` fails the build (layers.Store.get and
 * publish). */
/* S := Invalid(S) */
inline invalid() {
	if
	:: S.mode == M_STEP -> S.pc = RUN; S.keyed = 0; S.klk = 0; S.kfk = 0; S.kfg = 0; S.owns = 0
	:: else -> S.pc = STEP_END
	fi
}

/* Calls, with the return label in the locals. */
/* S := RemoveTree(S, x, ret); S := Evict(S, k, ret) */
inline removeTree(x, ret) { S.pc = RT; S.rtd = x; S.rtOrig = dirs[x].name; S.rtRet = ret }
inline evict(k, ret) { S.pc = EV_OPEN; S.evk = k; S.evRet = ret }

/* Store.evict, from open (a broken entry), from collect or from the check after a boot. It returns
 * whether it removed the entry. */
/* S := EvReturn(S, ok) */
inline evReturn(ok) {
	S.evd = NODIR;
	if
	:: S.evRet == R_GC -> S.pc = GC_NEXT
	:: S.evRet == R_BC -> S.pc = BC_NEXT
	:: S.evRet == R_OPEN && ok -> missed() /* open: null, a miss */
	:: S.evRet == R_OPEN && !ok -> invalid() /* open: error.Invalid */
	fi
}

/* Safety. */
/* The invariants the configuration checks, in the state the step reached; then the choices are
 * set back to 0. Every step ends with it, in the atomic of the process that took the step. */
inline check() {
#ifdef CHK_TypeOK
	/* Names, parts, keys and the sets' members are in range by their encoding; the rest: */
	TypeOK = ((gc & (gc - 1)) == 0);
	for (ix : 0 .. ND - 1) {
		TypeOK = TypeOK && (ex[ix] & (ex[ix] - 1)) == 0 && (sh[ix] & ~((1 << (ND - 1)) - 1)) == 0
	}
	for (ix : 0 .. NK - 1) { TypeOK = TypeOK && kino[ix] <= kgen[ix] && kgen[ix] < 255 }
	assert(TypeOK);
#endif
/* A job never takes an entry half published, half evicted or wrong. */
#ifdef CHK_NoBadRead
	NoBadRead = !badRead;
	assert(NoBadRead);
#endif
/* What a job holds stays published and whole until it lets go: a held layer is never evicted,
 * renamed or emptied under it. */
#ifdef CHK_HeldIntact
	HeldIntact = 1;
	for (jx : 0 .. NP - 1) {
		for (ix : 0 .. ND - 1) { HeldIntact = HeldIntact && (!HAS(st[jx].held, ix) || INTACT(ix)) }
	}
	assert(HeldIntact);
#endif
/* At most one process runs a step's key at a time (lockKey's purpose). */
#ifdef CHK_KeyMutex
	KeyMutex = 1;
	for (ix : 0 .. NSK - 1) {
		cn = 0;
		for (jx : 0 .. NP - 1) {
			if
			:: st[jx].owns && st[jx].key == ix -> cn++
			:: else
			fi
		}
		KeyMutex = KeyMutex && cn <= 1
	}
	assert(KeyMutex);
#endif
/* No crash, of a process or the machine, leaves an entry that open would take whose tree is not
 * whole. */
#ifdef CHK_NoWrongValid
	NoWrongValid = 1;
	for (ix : 0 .. ND - 1) {
		NoWrongValid = NoWrongValid && (!VALIDATES(ix) || (dirs[ix].fsOk && dirs[ix].parts == PARTS))
	}
	assert(NoWrongValid);
#endif
/* A step's upper is never deleted under it by another process. */
#ifdef CHK_NoLostUpper
	NoLostUpper = !lostUpper;
	assert(NoLostUpper);
#endif
/* One entry per key (renameat2's NOREPLACE). */
#ifdef CHK_OnePub
	OnePub = 1;
	for (jx : 0 .. NK - 1) {
		cn = 0;
		for (ix : 0 .. ND - 1) {
			if
			:: ISPUB(ix, jx) -> cn++
			:: else
			fi
		}
		OnePub = OnePub && cn <= 1
	}
	assert(OnePub);
#endif
/* A build that built its layer gets one: its own published, or the one another builder stored.
 * Publishing first, a refused rename then a collect evicting the other builder's layer before the
 * lookup failed the build for nothing (found by store_stress.zig, after #299). */
#ifdef CHK_NoBuildLost
	NoBuildLost = 1;
	for (jx : 0 .. NP - 1) { NoBuildLost = NoBuildLost && !st[jx].lost }
	assert(NoBuildLost);
#endif
/* syncLayers' promise: a step's entry a finished job published is not lost by a crash. An eviction
 * may take it; a crash may not put it back to a `.tmp-`. */
#ifdef CHK_NoLostPublish
	NoLostPublish = 1;
	for (ix : 0 .. ND - 1) { NoLostPublish = NoLostPublish && (!HAS(promised, ix) || dirs[ix].name != N_TMP) }
	assert(NoLostPublish);
#endif
/* An older format's entry does not stay: no key reaches it, so nothing but collect can take it, and
 * every job's end does. Under the cap it goes all the same: it is not whole to collect
 * (entryLooksWhole), so an upgrade across store_format empties layers/ at its first job's end, not
 * "under the cap". */
#ifdef CHK_OldGoes
	OldGoes = !(TERMINATED && crashes == 0) || dirs[OLDID].name == N_NONE;
	assert(OldGoes);
#endif
	cd = 0; cm = 0; cb = 0; ck0 = 0; ck1 = 0; ck2 = 0; ck3 = 0;
	ix = 0; jx = 0; dx = 0; ky = 0; hm = 0; cn = 0; nv = 0; gv = 0; gone = 0; back = 0;
	TypeOK = 0; NoBadRead = 0; HeldIntact = 0; KeyMutex = 0; NoWrongValid = 0; NoLostUpper = 0;
	OnePub = 0; NoBuildLost = 0; NoLostPublish = 0; OldGoes = 0
}

/* ------------------------------------------------------------------------------------------- */

/* Runner ME: Proc(ME), an option an action (or a branch of one). Crash(ME) is Env's (crash()). */
proctype Runner() {
	do
	:: atomic {
	if
	/* The job's steps. */

	/* lockKey. createFile(truncate = false) makes the file when the path names none. */
	/* LkCreate */
	:: d_step { S.pc == LK_CREATE ->
		ky = S.key;
		if
		:: kino[ky] == 0 -> kgen[ky]++; kino[ky] = kgen[ky]; S.kfk = ky; S.kfg = kgen[ky]
		:: else -> S.kfk = ky; S.kfg = kino[ky]
		fi;
		S.pc = LK_FLOCK }
	/* lockKey's flock(LOCK_EX | LOCK_NB); on failure the file is closed, and the poll (folded
	 * in, as it touches nothing shared) tries again, or a step's wait ends on a cancel or a
	 * timeout (`stop`, Backend.abort) and the step fails. A build's publish waits only for
	 * another publish of its layer, and is not cancelled (layers.Store.stop). */
	/* LkFlock */
	:: d_step { S.pc == LK_FLOCK && KFREE(S.kfk, S.kfg) -> S.klk = 1; S.pc = LK_SAME }
	:: d_step { S.pc == LK_FLOCK && !KFREE(S.kfk, S.kfg) -> S.kfk = 0; S.kfg = 0; S.pc = LK_CREATE }
	:: d_step { S.pc == LK_FLOCK && !KFREE(S.kfk, S.kfg) && S.mode == M_STEP ->
		S.kfk = 0; S.kfg = 0; S.pc = STEP_END }
	/* sameFile in lockKey: the lock counts only on the file the path names now; else closed
	 * (its flock with it) and again. */
	/* LkSame */
	:: d_step { S.pc == LK_SAME ->
		ky = S.key;
		if
		:: kino[ky] != 0 && S.kfk == ky && S.kfg == kino[ky] -> S.owns = (S.mode == M_STEP); S.pc = S.after
		:: else -> S.klk = 0; S.kfk = 0; S.kfg = 0; S.pc = LK_CREATE
		fi }
	/* Store.open: the entry's lock file opened (no entry or no lock file: a miss). */
	/* OpFile */
	:: d_step { S.pc == OP_FILE ->
		ky = S.key; lowestPub(ky);
		if
		:: dx != NODIR && (dirs[dx].parts & LOCK) -> S.opd = dx; S.pc = OP_FLOCK
		:: else -> missed()
		fi }
	/* open's flock(LOCK_SH), blocking: waits out an eviction. */
	/* OpFlock */
	:: d_step { S.pc == OP_FLOCK && ex[S.opd] == 0 ->
		sh[S.opd] = sh[S.opd] | BIT(MEID); S.pc = OP_SAME }
	/* open's sameFile: an entry evicted meanwhile leaves the path naming nothing, or another
	 * entry's lock: a miss. */
	/* OpSame */
	:: d_step { S.pc == OP_SAME ->
		dx = S.opd;
		if
		:: ISPUB(dx, S.key) && (dirs[dx].parts & LOCK) -> S.pc = OP_READ
		:: else -> sh[dx] = sh[dx] & ~BIT(MEID); S.opd = NODIR; missed()
		fi }
	/* open's readEntry. Whole: the job holds it to its end (Backend.held, layers.Store.held)
	 * and the step replays or the build stacks it. Not whole: closed, then evicted by name. */
	/* OpRead */
	:: d_step { S.pc == OP_READ ->
		dx = S.opd;
		if
		:: VALIDATES(dx) ->
			badRead = badRead || !INTACT(dx); S.held = S.held | BIT(dx); S.opd = NODIR; S.pc = STEP_END
		:: else -> sh[dx] = sh[dx] & ~BIT(MEID); S.opd = NODIR; ky = S.key; evict(ky, R_OPEN)
		fi }
	/* The step's exec or the build's RUN or COPY. A success is published when the claim has a
	 * key: publishTop moves the top layer with Store.publish while the key's lock is held (the
	 * claim is released at the step's end). A build publishes through layers.Store.publish,
	 * which takes the key's lock first when BuildHoldsKeyLock and did not before, and under it
	 * looks the key up before it publishes when BuildLooksUpFirst (`lookup`), or publishes
	 * first (`retry`) as #299 did. */
	/* Run: ok = FALSE, then ok = TRUE by its cases. */
	:: d_step { S.pc == RUN -> S.pc = STEP_END }
	:: d_step { S.pc == RUN && S.mode == M_BUILD && BUILDHOLDS && LOOKUPFIRST ->
		S.pc = LK_CREATE; S.after = OP_FILE; S.mode = M_LOOKUP }
	:: d_step { S.pc == RUN && S.mode == M_BUILD && BUILDHOLDS && !LOOKUPFIRST ->
		S.pc = LK_CREATE; S.after = PB_MKDIR }
	:: d_step { S.pc == RUN && ((S.mode == M_BUILD && !BUILDHOLDS) || (S.mode != M_BUILD && S.keyed)) ->
		S.pc = PB_MKDIR }
	/* Store.publishTimed. layers/.tmp-<key>-<n> made. Nothing of it is on disk until its sync. */
	/* PbMkdir */
	:: d_step { S.pc == PB_MKDIR ->
		dx = MEID;
		dirs[dx].name = N_TMP; dirs[dx].key = S.key; dirs[dx].parts = 0; dirs[dx].fsOk = 1;
		dirs[dx].recOk = 1; dirs[dx].synced = 0; dirs[dx].linked = 0; dirs[dx].old = 0;
		S.moved = 0; S.pc = PB_WRITE }
	/* log and fc written; into a directory that is gone they fail, and the errdefer runs. */
	/* PbWrite */
	:: d_step { S.pc == PB_WRITE ->
		dx = MEID;
		if
		:: dirs[dx].name == N_NONE -> S.pc = PB_FAIL
		:: else -> dirs[dx].parts = dirs[dx].parts | REC; S.pc = PB_LOCK
		fi }
	/* The lock file made and held shared before the entry is visible. */
	/* PbLock: enabled when Gone, or when no one holds the lock exclusively. */
	:: d_step { S.pc == PB_LOCK && (dirs[MEID].name == N_NONE || ex[MEID] == 0) ->
		dx = MEID;
		if
		:: dirs[dx].name == N_NONE -> S.pc = PB_FAIL
		:: else -> dirs[dx].parts = dirs[dx].parts | LOCK; sh[dx] = sh[dx] | BIT(dx); S.pc = PB_MOVE
		fi }
	/* The upper renamed in as fs. */
	/* PbMove */
	:: d_step { S.pc == PB_MOVE ->
		dx = MEID;
		if
		:: dirs[dx].name == N_NONE -> S.pc = PB_FAIL
		:: else -> dirs[dx].parts = dirs[dx].parts | FS; dirs[dx].fsOk = 1; S.moved = 1; S.pc = PB_BACK
		fi }
	/* writeBack: the tree's data written and waited for, no journal commit, so nothing here is
	 * durable yet (a large tree's syncDisk is the same step and the next one at once; the model
	 * takes the fsyncs' promise only in pb_sync, and a syncfs keeps it). Since #309 the meta
	 * comes after this, so it counts a tree that is written (treeBytes). */
	/* PbBack */
	:: d_step { S.pc == PB_BACK -> S.pc = PB_META }
	:: d_step { S.pc == PB_BACK && werrors < MAXWERR ->
		werrors++; S.werr = 1; S.pc = (HEEDSYNC -> PB_FAIL : PB_META) }
	/* The meta written and its writeback started, after the tree: one journal commit takes the
	 * entry whole (#309). Into a directory that is gone it fails. */
	/* PbMeta */
	:: d_step { S.pc == PB_META ->
		dx = MEID;
		if
		:: dirs[dx].name == N_NONE -> S.pc = PB_FAIL
		:: else -> dirs[dx].parts = dirs[dx].parts | META; S.pc = PB_SYNC
		fi }
	/* syncEntries, every file and directory fsynced from its threads, and the meta's fsync (or
	 * syncDisk). Everything the rename will name is on disk. A failed one is error.Sync. The
	 * model credits only this entry. */
	/* A sync that fails (`syncFails`, a write the disk refused): publishTimed fails with
	 * error.Sync, unless HeedSyncErrors is off, the mutant. */
	/* PbSync */
	:: d_step { S.pc == PB_SYNC ->
		dx = MEID;
		if
		:: SYNCBEFORE && dirs[dx].name != N_NONE -> dirs[dx].synced = 1
		:: else
		fi;
		S.pc = PB_RENAME }
	:: d_step { S.pc == PB_SYNC && werrors < MAXWERR ->
		werrors++; S.werr = 1; S.pc = (HEEDSYNC -> PB_FAIL : PB_RENAME) }
	/* renameat2(RENAME_NOREPLACE): visible whole, or not at all when the key has an entry. The
	 * job holds it from here (publishTop; layers.Store), and a step's goes on the job's list
	 * for syncLayers (Backend.published; a build layer's does not, so a crash may lose its
	 * rename: a miss). */
	/* PbRename */
	:: d_step { S.pc == PB_RENAME ->
		ky = S.key; lowestPub(ky);
		if
		:: dirs[MEID].name == N_TMP && dx == NODIR ->
			dx = MEID;
			dirs[dx].name = N_PUB; S.held = S.held | BIT(dx); S.moved = 0; S.pc = STEP_END;
			if
			:: S.mode == M_STEP -> S.pubd = S.pubd | BIT(dx)
			:: else
			fi
		:: else -> S.pc = PB_FAIL
		fi }
	/* publish's errdefer: the lock closed, the upper renamed back when it moved, and the
	 * temporary entry removed; an upper that cannot be put back is left there and logged. A
	 * step goes on uncached (publishTop); a build takes the entry that won
	 * (layers.Store.publish: open again). */
	/* PbFail */
	:: d_step { S.pc == PB_FAIL ->
		dx = MEID;
		nv = (S.mode == M_BUILD -> OP_FILE : STEP_END);
		back = !S.moved || (dirs[dx].parts & FS);
		gone = (dirs[dx].name == N_NONE);
		sh[dx] = sh[dx] & ~BIT(dx);
		lostUpper = lostUpper || (S.moved && !((dirs[dx].parts & FS) && dirs[dx].fsOk));
		if
		:: S.moved && (dirs[dx].parts & FS) -> dirs[dx].parts = dirs[dx].parts & ~FS
		:: else
		fi;
		/* After a lookup under the lock missed, a refused publish fails the build (`try`);
		 * a
		 * disk that failed the sync fails it honestly. */
		S.lost = (S.mode == M_LOOKUP && !S.werr);
		S.moved = 0;
		if
		:: S.mode == M_BUILD -> S.mode = M_RETRY
		:: else
		fi;
		if
		:: back && !gone -> removeTree(dx, nv)
		:: else -> S.pc = nv
		fi }
	/* The claim released (`defer claim.release`; layers.Store.publish's key lock's `defer`). */
	/* StepEnd: Begin's member with key 0 (or the job's end), then with key 1. */
	:: d_step { S.pc == STEP_END ->
		nv = S.step + 1; hm = S.held; cn = S.life; gv = S.pubd; begin(ME, 0) }
	:: d_step { S.pc == STEP_END && NK > 1 && !PASTSTEPS(S.step + 1, S.life) ->
		nv = S.step + 1; hm = S.held; cn = S.life; gv = S.pubd; begin(ME, 1) }
	/* The job's end (Backend.deinit): its layers let go, layers/ fsynced if it published
	 * (syncLayers: every rename so far is on disk, and the model credits what the directory
	 * held), then collect. */
	/* End */
	:: d_step { S.pc == END ->
		for (ix : 0 .. ND - 1) {
			if
			:: HAS(S.held, ix) -> sh[ix] = sh[ix] & ~PMASK(ME)
			:: else
			fi
		}
		S.held = 0; S.pc = END_SYNC }
	/* EndSync */
	:: d_step { S.pc == END_SYNC ->
		if
		:: S.pubd != 0 && SYNCLAYERS ->
			for (ix : 0 .. ND - 1) {
				if
				:: dirs[ix].name == N_PUB -> dirs[ix].linked = 1
				:: else
				fi
			}
		:: else
		fi;
		for (ix : 0 .. ND - 1) {
			if
			:: HAS(S.pubd, ix) && dirs[ix].name == N_PUB -> promised = promised | BIT(ix)
			:: else
			fi
		}
		S.pubd = 0; S.pc = GC_LOCK }

	/* Store.collect. */

	/* gc.lock, exclusive and non-blocking; layers/ listed. An entry made after the listing may
	 * be missed, as readdir allows. */
	/* GcLock */
	:: d_step { S.pc == GC_LOCK ->
		if
		:: gc == 0 ->
			gc = BIT(ME); S.todo = 0;
			for (ix : 0 .. ND - 1) {
				if
				:: dirs[ix].name != N_NONE -> S.todo = S.todo | BIT(ix)
				:: else
				fi
			}
			S.pc = GC_NEXT
		:: else -> S.pc = DONE
		fi }
	/* One entry, by the name it has now, the first of the listing left. */
	/* GcNext, the listing done */
	:: d_step { S.pc == GC_NEXT && S.todo == 0 ->
		S.ktodo = 0;
		for (ix : 0 .. NK - 1) {
			if
			:: kino[ix] != 0 -> S.ktodo = S.ktodo | BIT(ix)
			:: else
			fi
		}
		S.pc = DK_NEXT }
	/* GcNext, an entry: cd \in First(ME, todo), and cb whether an entry that looks whole is
	 * evicted (past the cap). */
	:: atomic { S.pc == GC_NEXT && S.todo != 0 ->
		d_step { cm = S.todo; first() };
		pick();
		if
		:: cb = 0
		:: dirs[cd].name == N_PUB && LOOKSWHOLE(cd) -> cb = 1
		fi;
		skip; /* an if, a do or pick() may not end in a d_step */
		d_step {
			dx = cd;
			ky = dirs[dx].key;
			S.todo = S.todo & ~BIT(dx);
			if
			:: dirs[dx].name == N_NONE -> skip
			/* .dead-: removed */
			:: dirs[dx].name == N_DEAD -> removeTree(dx, GC_NEXT)
			/* .tmp-: removed only when its key's lock is free, under that lock
			 * (createFile,
			 * LOCK_EX | LOCK_NB, removeTree, then the deferred close). */
			:: dirs[dx].name == N_TMP ->
				if
				:: kino[ky] == 0 ->
					kgen[ky]++; kino[ky] = kgen[ky];
					S.kfk = ky; S.kfg = kgen[ky]; S.klk = 1; removeTree(dx, GC_UNLOCK)
				:: else ->
					gv = kino[ky];
					if
					:: KFREE(ky, gv) -> S.kfk = ky; S.kfg = gv; S.klk = 1; removeTree(dx, GC_UNLOCK)
					:: else
					fi
				fi
			/* An entry: not whole (an older format's among them) is evicted; past the
			 * cap, the
			 * layers no job holds go, any of them here. */
			:: dirs[dx].name == N_PUB ->
				if
				:: LOOKSWHOLE(dx) && !cb -> skip
				:: else -> evict(ky, R_GC)
				fi
			fi } }
	/* GcUnlock */
	:: d_step { S.pc == GC_UNLOCK -> S.kfk = 0; S.kfg = 0; S.klk = 0; S.pc = GC_NEXT }
	/* dropKeyLocks: keys/ listed, each lock file taken exclusively and non-blocking, then its
	 * path deleted. */
	/* DkNext */
	:: d_step { S.pc == DK_NEXT ->
		if
		:: S.ktodo == 0 -> gc = 0; S.pc = DONE
		:: else ->
			ky = (HAS(S.ktodo, 0) -> 0 : 1);
			S.ktodo = S.ktodo & ~BIT(ky);
			if
			:: kino[ky] != 0 && KFREE(ky, kino[ky]) -> S.kfk = ky; S.kfg = kino[ky]; S.klk = 1; S.pc = DK_DEL
			:: else
			fi
		fi }
	/* DkDel */
	:: d_step { S.pc == DK_DEL ->
		kino[S.kfk] = 0; S.kfk = 0; S.kfg = 0; S.klk = 0; S.pc = DK_NEXT }

	/* Store.checkOncePerBoot. */

	/* Store.checkOncePerBoot, before a job's first step (Backend.init): a job that finds the
	 * mark goes on; else it waits for gc.lock (blocking, as a collect holds it a moment), looks
	 * at the mark again, and evicts every entry whose tree is not what meta counted. A job
	 * waits for the check, so no job holds a layer it could evict. */
	/* Boot: goes on (Begin's member with key 0, then key 1), or waits for gc.lock. */
	:: d_step { S.pc == BOOT && (booted || !CHECKBOOT) ->
		nv = 1; hm = 0; cn = S.life; gv = 0; begin(ME, 0) }
	:: d_step { S.pc == BOOT && (booted || !CHECKBOOT) && NK > 1 ->
		nv = 1; hm = 0; cn = S.life; gv = 0; begin(ME, 1) }
	:: d_step { S.pc == BOOT && !(booted || !CHECKBOOT) && gc == 0 ->
		gc = BIT(ME); S.todo = 0;
		for (ix : 0 .. ND - 1) {
			if
			:: dirs[ix].name == N_PUB -> S.todo = S.todo | BIT(ix)
			:: else
			fi
		}
		S.pc = BC_NEXT }
	/* BcNext, the check done (key 0, then key 1) */
	:: d_step { S.pc == BC_NEXT && S.todo == 0 ->
		booted = 1; gc = 0; nv = 1; hm = 0; cn = S.life; gv = 0; begin(ME, 0) }
	:: d_step { S.pc == BC_NEXT && S.todo == 0 && NK > 1 ->
		booted = 1; gc = 0; nv = 1; hm = 0; cn = S.life; gv = 0; begin(ME, 1) }
	/* BcNext, an entry: cd \in First(ME, todo) */
	:: atomic { S.pc == BC_NEXT && S.todo != 0 ->
		d_step { cm = S.todo; first() };
		pick();
		skip; /* an if, a do or pick() may not end in a d_step */
		d_step {
			dx = cd;
			S.todo = S.todo & ~BIT(dx);
			if
			:: dirs[dx].name == N_PUB && !ASCOUNTED(dx) -> ky = dirs[dx].key; evict(ky, R_BC)
			:: else
			fi } }

	/* Store.evict. */

	/* The lock file opened by the entry's name; an entry without one is taken without a lock.
	 * No entry: the rename below fails, and so does the eviction. */
	/* EvOpen */
	:: d_step { S.pc == EV_OPEN ->
		ky = S.evk; lowestPub(ky);
		if
		:: dx == NODIR -> evReturn(0)
		:: else ->
			if
			:: dirs[dx].parts & LOCK -> S.evd = dx; S.pc = EV_FLOCK
			:: else -> S.evd = NODIR; S.pc = EV_RENAME
			fi
		fi }
	/* evictOpened's LOCK_EX | LOCK_NB: a job holding it keeps it. */
	/* EvFlock */
	:: d_step { S.pc == EV_FLOCK ->
		dx = S.evd;
		if
		:: sh[dx] == 0 && ex[dx] == 0 -> ex[dx] = BIT(ME); S.pc = (EVRECHECK -> EV_SAME : EV_RENAME)
		:: else -> evReturn(0)
		fi }
	/* sameFile on the lock (the fix): an entry evicted by another runner since its lock file
	 * was opened left that file unlinked and free, and the path may name an entry published
	 * since. The lock, on a file no path names, is kept until the deferred close (evict). */
	/* EvSame */
	:: d_step { S.pc == EV_SAME ->
		dx = S.evd;
		if
		:: ISPUB(dx, S.evk) && (dirs[dx].parts & LOCK) -> S.pc = EV_RENAME
		:: else -> ex[dx] = 0; evReturn(0)
		fi }
	/* Renamed to .dead-<n> by name, then removed under the lock (the close is evict's `defer`). */
	/* EvRename */
	:: d_step { S.pc == EV_RENAME ->
		ky = S.evk; lowestPub(ky);
		if
		/* Removed by the dead name, which it has from here on. */
		:: dx != NODIR -> dirs[dx].name = N_DEAD; removeTree(dx, EV_DONE)
		:: else ->
			if
			:: S.evd != NODIR -> ex[S.evd] = 0
			:: else
			fi;
			evReturn(0)
		fi }
	/* The deferred close. Without it (~EvictUnlocks, a liveness mutant) the lock stays on the
	 * unlinked file, and open's blocking LOCK_SH on it, opened before the rename, waits for
	 * ever. */
	/* EvDone */
	:: d_step { S.pc == EV_DONE ->
		if
		:: S.evd != NODIR && EVUNLOCK -> ex[S.evd] = 0
		:: else
		fi;
		evReturn(1) }
	/* removeTree over std.Io.Dir.deleteTree: the directory's entries deleted one at a time in
	 * readdir's order through the descriptor it opened, so a directory renamed meanwhile is
	 * emptied where it went; the tree's contents go before the tree itself. Then the directory
	 * is removed by the name it had, and a name that names nothing now is no error
	 * (deleteTree's FileNotFound). */
	/* Rt: \E x \in parts, an option a part ("fs" is emptied, then removed), and the end. */
	:: d_step { S.pc == RT && (dirs[S.rtd].parts & META) ->
		dirs[S.rtd].parts = dirs[S.rtd].parts & ~META }
	:: d_step { S.pc == RT && (dirs[S.rtd].parts & REC) ->
		dirs[S.rtd].parts = dirs[S.rtd].parts & ~REC }
	:: d_step { S.pc == RT && (dirs[S.rtd].parts & LOCK) ->
		dirs[S.rtd].parts = dirs[S.rtd].parts & ~LOCK }
	:: d_step { S.pc == RT && (dirs[S.rtd].parts & FS) && dirs[S.rtd].fsOk ->
		dirs[S.rtd].fsOk = 0 }
	:: d_step { S.pc == RT && (dirs[S.rtd].parts & FS) && !dirs[S.rtd].fsOk ->
		dirs[S.rtd].parts = dirs[S.rtd].parts & ~FS }
	:: d_step { S.pc == RT && dirs[S.rtd].parts == 0 ->
		dx = S.rtd;
		if
		:: dirs[dx].name == S.rtOrig ->
			dirs[dx].name = N_NONE; dirs[dx].key = 0; dirs[dx].parts = 0; dirs[dx].fsOk = 0;
			dirs[dx].recOk = 0; dirs[dx].synced = 0; dirs[dx].linked = 0; dirs[dx].old = 0
		:: else
		fi;
		S.rtd = NODIR; S.rtOrig = N_NONE; S.pc = S.rtRet }

	fi;
	d_step { check() } }
	od
}

/* What happens to the processes. */
/* A process dies between two system calls: the kernel closes its files, so its flocks go; what it
 * made stays. */
/* Crash(q): Env's, not runner q's, so that a runner's steps are Proc(q) and nothing else, which is
 * what the module's weak fairness is of. Env stays at its loop's head, as a runner does, so the
 * states are the same whichever process takes the step. */
inline crash(q) {
	d_step { NP > (q) && crashes < MAXCRASH && st[q].pc != DONE && st[q].pc != CRASHED ->
		crashes++;
		idle(q); st[q].pc = CRASHED;
		for (ix : 0 .. ND - 1) { sh[ix] = sh[ix] & ~PMASK(q); ex[ix] = ex[ix] & ~BIT(q) }
		gc = gc & ~BIT(q) }
}

/* Crash, MachineCrash, Corrupt, and Next's step of a terminated system, which changes nothing.
 * Env is always at an end label and the runners never are, so a state with no step is an invalid
 * end state to SPIN exactly when it is a deadlock of the module: no step, and not ended. */
proctype Env() {
end:
	do
	:: atomic {
	if
	:: crash(0)
	:: crash(1)
	:: crash(2)
	:: crash(3)
	/* The machine dies: every process, every file's data no one synced, and any publish's
	 * rename no directory sync covered (syncLayers), which leaves the entry a `.tmp-` again.
	 * Other metadata (creates, renames, unlinks) is taken as kept in order, as a journal keeps
	 * it: a crash keeping less is a crash at an earlier state, with no more synced data, which
	 * this action also explores. Lost data is taken at its worst for a reader: the record and
	 * meta survive (so the entry still validates) and the tree does not. Every process starts
	 * again, a job of one step of the new boot, whose mark is not there yet. */
	/* MachineCrash: cb := lost \in SUBSET cm, a directory at a time. */
	:: atomic { mcrashes < MC ->
		d_step {
			for (ix : 0 .. ND - 1) {
				if
				:: dirs[ix].name == N_PUB && !dirs[ix].linked -> cm = cm | BIT(ix)
				:: else
				fi
			}
		};
		do
		:: cm == 0 -> break
		:: cm != 0 && HAS(cm, cd) -> cb = cb | BIT(cd); cm = cm & ~BIT(cd); cd++
		:: cm != 0 && HAS(cm, cd) -> cm = cm & ~BIT(cd); cd++
		:: cm != 0 && !HAS(cm, cd) -> cd++
		od;
		skip; /* an if, a do or pick() may not end in a d_step */
		d_step {
			mcrashes++;
			for (jx : 0 .. NP - 1) { idle(jx); st[jx].pc = BOOT; st[jx].life = mcrashes }
			for (ix : 0 .. ND - 1) {
				sh[ix] = 0; ex[ix] = 0;
				if
				:: HAS(cb, ix) -> dirs[ix].name = N_TMP
				:: else
				fi;
				if
				:: dirs[ix].name != N_NONE && !dirs[ix].synced -> dirs[ix].fsOk = 0
				:: else
				fi
			}
			gc = 0;
			booted = 0 } }
	/* A hand changes an entry's record, its length kept: only open's sha256 sees it, and evicts
	 * it. */
	/* Corrupt */
	:: atomic { corrupts < MAXCORR &&
		(CORRUPTIBLE(0) || CORRUPTIBLE(1) || CORRUPTIBLE(2) || CORRUPTIBLE(3) ||
		 CORRUPTIBLE(4) || CORRUPTIBLE(5) || CORRUPTIBLE(6) || CORRUPTIBLE(7)) ->
		d_step {
			for (ix : 0 .. ND - 1) {
				if
				:: CORRUPTIBLE(ix) -> cm = cm | BIT(ix)
				:: else
				fi
			}
		};
		pick();
		skip; /* an if, a do or pick() may not end in a d_step */
		d_step { dirs[cd].recOk = 0; corrupts++ } }
#ifdef LIVENESS
	/* Any state may stutter, as [Next]_vars lets it: with SPIN's weak fairness (pan -f) Env must
	 * move whenever it can, and this is the move that forces nothing, so a crash, the machine's or
	 * the hand's change is never forced, as the module never forces one, while a runner that can
	 * take a step must take one, which is WF_vars(Proc(p)). */
	:: booted || !booted -> skip
#else
	:: atomic { TERMINATED -> skip }
#endif
	fi;
	d_step { check() } }
	od
}

/* Liveness, under weak fairness of each process. */
/* Every process that can take a step takes one; crashes, the machine's and the hand's changes are
 * never forced. */
/* Liveness, the module's temporal properties, checked one at a time (pan -a -f -N <name>) on a
 * configuration that defines LIVENESS. The module's fairness is WF_vars(Proc(p)) for each p, which
 * is SPIN's weak fairness of each runner process: Proc(p) is enabled exactly when runner p has an
 * executable option (Crash is Env's), and every one of its steps changes the state (each sets its
 * pc, or takes a member from a set it works through). Env is fair too, which its stutter keeps
 * from forcing anything. */
#define INLOCK(q) (NP > (q) && st[q].pc >= LK_CREATE && st[q].pc <= LK_SAME)
/* A claim waiting on its key's lock gets it, or is cancelled, or its process dies: a holder that
 * finishes or crashes lets it go on. */
#ifdef LTL_WaitEnds
ltl WaitEnds { [] ((INLOCK(0) -> <> !INLOCK(0)) && (INLOCK(1) -> <> !INLOCK(1)) &&
                   (INLOCK(2) -> <> !INLOCK(2)) && (INLOCK(3) -> <> !INLOCK(3))) }
#endif
/* Every job ends (and with it every blocking flock). */
#ifdef LTL_AllEnd
ltl AllEnd { <> TERMINATED }
#endif

/* Init: SPIN's first state, then one step to each of the module's initial states (each runner's
 * first key chosen into ck0 .. ck3), and the processes are made: init is pid 0, runner q pid q+1, Env
 * pid NP+1. */
init {
	atomic {
		assert(NP <= 4 && ND <= 8 && NK <= 2 && NS <= 2 && MC <= 1);
		/* Unrolled: a hidden loop counter would not survive the search backing up into it. */
		select(ck0 : 0 .. NK - 1);
		if :: NP > 1 -> select(ck1 : 0 .. NK - 1) :: else fi;
		if :: NP > 2 -> select(ck2 : 0 .. NK - 1) :: else fi;
		if :: NP > 3 -> select(ck3 : 0 .. NK - 1) :: else fi;
		skip; /* an if, a do or pick() may not end in a d_step */
		d_step {
			for (ix : 0 .. ND - 1) {
				dirs[ix].name = N_NONE; dirs[ix].key = 0; dirs[ix].parts = 0; dirs[ix].fsOk = 0;
				dirs[ix].recOk = 0; dirs[ix].synced = 0; dirs[ix].linked = 0; dirs[ix].old = 0;
				sh[ix] = 0; ex[ix] = 0
			}
			if
			:: OLDENTRY ->
				dirs[OLDID].name = N_PUB; dirs[OLDID].key = OLDKEY; dirs[OLDID].parts = PARTS;
				dirs[OLDID].fsOk = 1; dirs[OLDID].recOk = 1; dirs[OLDID].synced = 1;
				dirs[OLDID].linked = 1; dirs[OLDID].old = 1
			:: else
			fi;
			booted = 1;
			nv = 1; hm = 0; cn = 0; gv = 0;
			begin(0, ck0);
			if :: NP > 1 -> begin(1, ck1) :: else fi;
			if :: NP > 2 -> begin(2, ck2) :: else fi;
			if :: NP > 3 -> begin(3, ck3) :: else fi;
			check()
		};
		for (ix : 0 .. NP - 1) { run Runner() }
		run Env()
	}
}
