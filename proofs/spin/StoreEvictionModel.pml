/*
 * Eviction beside the layers, at the level of system calls (runner/src/native/evict.zig,
 * volumes.open, and oci/Store.zig's hold and ensure;
 * docs/decisions/0035-eviction-obeys-the-disk.md). StoreLockingModel.pml is the layers', whose lock
 * is inside each entry. Here the lock is beside the entry (`<dir>.lock`), and an eviction removes
 * it. SPIN checks it (proofs/README.md, "Eviction beside the layers").
 *
 * An entry is a directory a job uses by its path until the job ends: a volume, made in place by
 * whoever opens it first, or a tree (a rootfs, an image, a seed), made aside under the lock taken
 * exclusively and published by a rename. `Outer` and `Inner` are the one case of an entry inside
 * another's directory (a step user's volume under the same key as a root's, volumes.plan), whose
 * lock file goes with the outer's rename; a job holding the outer one can write what is at the
 * inner lock's name, so anything may be there (`planted`), and could delete a real lock, which is
 * no worse than the rm -r of the inner volume that job can do anyway. Each runner process runs
 * `Rounds` jobs of one entry each, then a collect. Any process may die between any two actions,
 * and the machine may die; the jobs after that find what the crash left.
 *
 * Actions name the code by function. Paths are relative to runner/src/native/.
 *
 * It was written first as a TLA+ module, StoreEviction.tla, and ported here action for action; the
 * module went once SPIN alone checked it (git show 9394a58e:proofs/tla/StoreEviction.tla). "The
 * module" below means this model as that module defined it: its actions, constants and fairness.
 * Each action is one atomic step of SPIN's, under the action's name, with what it stands for in
 * the code in the comment above it.
 *
 * A configuration (StoreEviction*.pml, written from the .cfg of the same name by cfg.py) defines
 * the constants, the invariants and the temporal properties it checks, then includes this file:
 *   NP ROUNDS MAXCRASH MC MAXPLANT MAXSTUCK  |Procs|, Rounds, MaxCrashes, MachineCrashes,
 *                                            MaxPlants, MaxStuck
 *   NK VOLS OUTER INNER                      |Keys|, the volumes' mask, Outer's and Inner's key
 *                                            (NK for NoKey)
 *   OPENRECHECK DOWNRECHECK EVLOCKS EVRECHECK INNERLOCK RENAMEFIRST SYNCRENAME SYNCFS CLEARPLANT
 *   STUCKGOES                                the module's Boolean constants, 0 or 1, in its order
 *   CHK_<Invariant>, LTL_<Property>          one for each the .cfg lists
 * and spin.sh defines LIVENESS when it checks the properties (spin -DLIVENESS).
 *
 * The module's values, encoded:
 *   Procs      0 .. NP-1; runner q is SPIN's process q+1, Env NP+1.
 *   Keys       0 .. NK-1 in TLC's order of the model values (cfg.py: by name, t1 before v1,
 *              v1 before v2), so CHOOSE over keys is the least, as TLC's.
 *   fd, fd2    <<k, g>> is (fdk, fdg) with g >= 1; NoFd is (0, 0).
 *   locks      lk[q*NK + k] is the generation of key k's lock file process q holds a flock on (0
 *              for none), lkx[q*NK + k] whether it is exclusive. A process holds at most one
 *              flock on a key's files at a time (each Add follows a Drop or a fresh descriptor;
 *              add() asserts it), so this is the set exactly.
 *   dead       by tree id: dp[i] whether a record with id i is there, and its key, synced, src
 *              and stuck. Ids are unique, as a tree is renamed to a dead name once; add asserts
 *              it. A record not there has every field 0.
 *   half, tmp, gc  bit masks over ids, keys and processes.
 *   CHOOSE     over records (GcDead's tree, MachineCrash's tree for a key): TLC's least, which
 *              orders a record by its fields in the order the module first names them (key,
 *              stuck, synced, src, id), FALSE before TRUE (rank()).
 *
 * The rest is StoreLockingModel.pml's: each action one step, choices made into cd, cm, cb and
 * ck0 .. ck2 before its d_step, temporaries hidden, check() at the end of every step (once a
 * process, after its actions' `if`), Crash Env's.
 */

#define NID 16
#define BIT(x) (1 << (x))
#define HAS(s, x) (((s) >> (x)) & 1)
#define ISVOL(k) HAS(VOLS, k)

/* pc */
#define OPEN 0
#define FLOCK_SH 1
#define SAME 2
#define LOOK 3
#define FLOCK_EX 4
#define SAME_EX 5
#define MAKE 6
#define DOWN 7
#define FLOCK_SH2 8
#define ASSUME 9
#define USE 10
#define GC_LOCK 11
#define GC_DEAD 12
#define GC_END 13
#define GC_NEXT 14
#define EV_OPEN 15
#define EV_FLOCK 16
#define EV_SAME 17
#define EV_INNER 18
#define EV_RENAME 19
#define EV_SYNC 20
#define EV_UNLINK 21
#define DONE 22
#define CRASHED 23

typedef Locals {
	unsigned pc : 5;
	unsigned round : 2;
	unsigned key : 2;
	unsigned fdk : 2;
	byte fdg;
	unsigned fd2k : 2;
	byte fd2g;
	byte held;
	unsigned todo : 3;
	unsigned evk : 2
};

/* The module's constants (the configuration's defines, above):
 *   Volumes            entries made in place (volumes.open)
 *   Trees              entries made aside and renamed in (ensure, Backend.seed)
 *   Outer, Inner       an entry in Volumes and the one inside it; NoKey when there is none
 *   MaxPlants          things jobs leave at the inner lock's name
 *   MaxStuck           dead trees that cannot be removed
 *   OpenRechecks       whoever takes a lock checks it is the file the path names (sameFile)
 *   DowngradeRechecks  ensure looks again after it gives up exclusive for shared
 *   EvictLocks         an eviction takes the lock exclusively, non-blocking
 *   EvictRechecks      an eviction checks its lock is on the file the path names
 *   TakesInnerLock     an eviction takes the lock of the entry inside the one it takes
 *   RenameFirst        the tree goes to a dead name before anything of it is deleted
 *   SyncsRename        that rename is on disk before anything of it is deleted
 *   SyncsFilesystem    removeDead syncs the filesystem, as it cannot know a rename's source
 *   ClearsPlanted      innerLock removes what is no regular file at the lock's name
 *   StuckStopsNothing  a dead tree that cannot be removed does not end the pass
 *
 * Its variables, declared here:
 *   st       each process's program counter and locals
 *   lockIno  <k>.lock: the generation of the file the path names, 0 for none
 *   lockGen  the last generation made, so a file made again is a new inode
 *   locks    flocks: <<<<key, generation>>, process, "sh" or "ex">>
 *   dirOf    the tree the name k names: its id, 0 for none
 *   nextId   the last tree id
 *   half     ids of trees something was deleted from
 *   tmp      keys with a tree being made aside (`.tmp-<key>`), by a live or dead maker
 *   dead     trees under a dead name: [id, key, synced, src, stuck]; `synced` its directory,
 *            `src` the directory it came from, which for a volume is another
 *   gc       who holds gc.lock
 *   planted  something no regular file is at the inner lock's name
 *   pinned   ghost: what a job planted kept a volume from going
 *   stopped  ghost: a dead tree that would not go ended a pass */
Locals st[NP];
byte lockIno[NK];
byte lockGen[NK];
byte lk[NP * NK];
bit lkx[NP * NK];
byte dirOf[NK];
byte nextId;
int half;
byte tmp;
bit dp[NID];
byte dkey[NID];
bit dsynced[NID];
bit dsrc[NID];
bit dstuck[NID];
byte gc;
bit planted;
byte crashes, mcrashes, plants, stucks;
bit pinned, stopped;

/* A choice made before a step's d_step; 0 in every stored state. */
byte cd, cm, cb;
byte ck0, ck1, ck2;

#ifdef NOHIDDEN
#define HIDDEN
#else
#define HIDDEN hidden
#endif
HIDDEN byte ix, jx, dx, ky, gv, cn;
HIDDEN int bestRank;
HIDDEN byte TypeOK, HeldWhole, NamedWhole, OneMaker, NotPinned, PassGoesOn, LocksExclude;

#define ME (_pid - 1)
#define S st[ME]
#define LK(q, k) lk[(q) * NK + (k)]
#define LKX(q, k) lkx[(q) * NK + (k)]
/* q holds a flock on <<k, g>> */
#define HOLDS(q, k, g) (NP > (q) && (g) != 0 && LK(q, k) == (g))
#define HOLDSEX(q, k, g) (HOLDS(q, k, g) && LKX(q, k))
/* Holders(<<k, g>>) = {}, and none of them exclusive */
#define FREE(k, g) (!HOLDS(0, k, g) && !HOLDS(1, k, g) && !HOLDS(2, k, g))
#define NOEX(k, g) (!HOLDSEX(0, k, g) && !HOLDSEX(1, k, g) && !HOLDSEX(2, k, g))
#define ENDED(q) (NP <= (q) || st[q].pc == DONE || st[q].pc == CRASHED)
#define TERMINATED (ENDED(0) && ENDED(1) && ENDED(2))
/* Begin(i) ends the job: i past the rounds. */
#define PAST(i) ((i) > ROUNDS)
/* A dead record's place in TLC's order of records: key, stuck, synced, src, id. */
#define LIVE(i) (dp[i] && !dstuck[i])
#define ANYLIVE (LIVE(1) || LIVE(2) || LIVE(3) || LIVE(4) || LIVE(5) || LIVE(6) || LIVE(7) || LIVE(8) || \
                 LIVE(9) || LIVE(10) || LIVE(11) || LIVE(12) || LIVE(13) || LIVE(14) || LIVE(15))
#define RANK(i) ((((dkey[i] * 2 + dstuck[i]) * 2 + dsynced[i]) * 2 + dsrc[i]) * NID + (i))

/* Add(<<k, g>>, q, m) */
inline add(q, k, g, m) {
	assert(LK(q, k) == 0);
	LK(q, k) = g; LKX(q, k) = m
}
/* Drop(<<k, g>>, q): q's flock on that inode let go */
inline drop(q, k, g) {
	if
	:: LK(q, k) == (g) -> LK(q, k) = 0; LKX(q, k) = 0
	:: else
	fi
}
/* locks \ Mine(q) */
inline dropMine(q) {
	for (ix : 0 .. NK - 1) { LK(q, ix) = 0; LKX(q, ix) = 0 }
}

/* st[q] := Idle */
/* `fd` the open lock file; `held` the tree the job's mounts name. */
inline idle(q) {
	st[q].pc = OPEN; st[q].round = 1; st[q].key = 0; st[q].fdk = 0; st[q].fdg = 0; st[q].fd2k = 0;
	st[q].fd2g = 0; st[q].held = 0; st[q].todo = 0; st[q].evk = 0
}

/* st[q] := the member of Begin(i) with key k */
inline begin(q, i, k) {
	idle(q);
	if
	:: PAST(i) -> st[q].pc = DONE
	:: else -> st[q].round = i; st[q].key = k
	fi
}

/* The file the path names, made if none (lockBeside). The entry inside another's directory:
 * createDirPath makes the directory first, a prefix of a key if no job opens it as a volume. */
/* Fresh(k) */
inline fresh(k) { lockGen[k]++; lockIno[k] = lockGen[k] }

/* EvFail(p) */
inline evFail() { S.fdk = 0; S.fdg = 0; S.fd2k = 0; S.fd2g = 0; S.pc = GC_NEXT }

/* The record with id i put in dead. */
inline addDead(i, k) {
	assert(i > 0 && i < NID && !dp[i]);
	dp[i] = 1; dkey[i] = k; dsynced[i] = 0; dsrc[i] = 0; dstuck[i] = 0
}
inline delDead(i) { dp[i] = 0; dkey[i] = 0; dsynced[i] = 0; dsrc[i] = 0; dstuck[i] = 0 }

/* dx := CHOOSE d \in {d \in dead : ~d.stuck} : TRUE, the least; NID for none. */
inline leastLive() {
	dx = NID; bestRank = 2147483647;
	for (ix : 1 .. NID - 1) {
		if
		:: dp[ix] && !dstuck[ix] && RANK(ix) < bestRank -> dx = ix; bestRank = RANK(ix)
		:: else
		fi
	}
}

inline check() {
/* Safety. */
#ifdef CHK_TypeOK
	TypeOK = ((gc & (gc - 1)) == 0);
	for (ix : 0 .. NK - 1) { TypeOK = TypeOK && lockIno[ix] <= lockGen[ix] && lockGen[ix] < 255 }
	assert(TypeOK);
#endif
/* What a job uses, it uses by its path: the name still names that tree, and nothing of it was
 * deleted, until the job ends. */
#ifdef CHK_HeldWhole
	HeldWhole = 1;
	for (jx : 0 .. NP - 1) {
		if
		:: st[jx].held != 0 ->
			cn = 0;
			for (ix : 0 .. NK - 1) { cn = cn || dirOf[ix] == st[jx].held }
			HeldWhole = HeldWhole && cn && !HAS(half, st[jx].held)
		:: else
		fi
	}
	assert(HeldWhole);
#endif
/* No name ever names a tree something was deleted from: an entry is whole or gone, whatever
 * crashes. */
#ifdef CHK_NamedWhole
	NamedWhole = 1;
	for (ix : 0 .. NK - 1) { NamedWhole = NamedWhole && !HAS(half, dirOf[ix]) }
	assert(NamedWhole);
#endif
/* Two jobs of one tree do not make it twice. */
#ifdef CHK_OneMaker
	OneMaker = 1;
	for (jx : 0 .. NP - 1) {
		for (ix : 0 .. NP - 1) {
			OneMaker = OneMaker && !(ix != jx && st[jx].pc == MAKE && st[ix].pc == MAKE &&
			                         st[jx].key == st[ix].key)
		}
	}
	assert(OneMaker);
#endif
/* Nothing a job leaves at the inner lock's name keeps a volume from going. */
#ifdef CHK_NotPinned
	NotPinned = !pinned;
	assert(NotPinned);
#endif
/* A dead tree that will not go ends no pass: it would end every pass. */
#ifdef CHK_PassGoesOn
	PassGoesOn = !stopped;
	assert(PassGoesOn);
#endif
/* At most one flock exclusive on an inode, none beside it shared. */
#ifdef CHK_LocksExclude
	/* Two flocks on one inode are both shared: per process at most one on a key's files, so two
	 * processes on the same generation. */
	LocksExclude = 1;
	for (ky : 0 .. NK - 1) {
		for (jx : 0 .. NP - 1) {
			for (ix : 0 .. NP - 1) {
				LocksExclude = LocksExclude &&
					!(ix != jx && LK(jx, ky) != 0 && LK(jx, ky) == LK(ix, ky) && (LKX(jx, ky) || LKX(ix, ky)))
			}
		}
	}
	assert(LocksExclude);
#endif
	/* Not the module's: the ids fit the arrays. */
	assert(nextId < NID);
	cd = 0; cm = 0; cb = 0; ck0 = 0; ck1 = 0; ck2 = 0;
	ix = 0; jx = 0; dx = 0; ky = 0; gv = 0; cn = 0; bestRank = 0;
	TypeOK = 0; HeldWhole = 0; NamedWhole = 0; OneMaker = 0; NotPinned = 0; PassGoesOn = 0;
	LocksExclude = 0
}

/* ------------------------------------------------------------------------------------------- */

proctype Runner() {
	do
	:: atomic {
	if
	/* A job. */

	/* A job (volumes.open, oci.Store.hold and ensure, Backend.seed). */
	/* Open */
	:: d_step { S.pc == OPEN ->
		ky = S.key;
		if
		:: lockIno[ky] == 0 -> fresh(ky)
		:: else
		fi;
		S.fdk = ky; S.fdg = lockIno[ky]; S.pc = FLOCK_SH;
		if
		/* lockBeside removes what is no regular file. */
		:: ky == INNER -> planted = 0
		:: else
		fi }
	/* flock(LOCK_SH), blocking: waits out a maker and an eviction. */
	/* FlockSh */
	:: d_step { S.pc == FLOCK_SH && NOEX(S.fdk, S.fdg) ->
		add(ME, S.fdk, S.fdg, 0); S.pc = SAME }
	/* sameFile: an eviction removed the file: closed, and again. */
	/* Same */
	:: d_step { S.pc == SAME ->
		if
		:: OPENRECHECK && lockIno[S.key] != S.fdg ->
			drop(ME, S.fdk, S.fdg); S.fdk = 0; S.fdg = 0; S.pc = OPEN
		:: else -> S.pc = LOOK
		fi }
	/* The directory, under the lock held shared. A volume is made here (mkdir, EEXIST fine); a
	 * tree missing is ensure's to make, so the lock goes exclusive; flock gives the shared one
	 * up first, so another may come between. */
	/* Look */
	:: d_step { S.pc == LOOK ->
		ky = S.key;
		if
		:: dirOf[ky] != 0 -> S.held = dirOf[ky]; S.pc = USE
		:: dirOf[ky] == 0 && ISVOL(ky) ->
			nextId++; dirOf[ky] = nextId; S.held = nextId; S.pc = USE
		:: else -> drop(ME, S.fdk, S.fdg); S.pc = FLOCK_EX
		fi }
	/* FlockEx */
	:: d_step { S.pc == FLOCK_EX && FREE(S.fdk, S.fdg) ->
		add(ME, S.fdk, S.fdg, 1); S.pc = SAME_EX }
	/* Looked at again under the lock: a maker came first, or the file went. */
	/* SameEx */
	:: d_step { S.pc == SAME_EX ->
		ky = S.key;
		if
		:: OPENRECHECK && lockIno[ky] != S.fdg ->
			drop(ME, S.fdk, S.fdg); S.fdk = 0; S.fdg = 0; S.pc = OPEN
		:: else ->
			if
			:: dirOf[ky] != 0 -> S.pc = DOWN
			:: else -> tmp = tmp | BIT(ky); S.pc = MAKE
			fi
		fi }
	/* The maker's rename, its tree synced first (ensure, adoptSeed). */
	/* Make */
	:: d_step { S.pc == MAKE ->
		ky = S.key; nextId++; dirOf[ky] = nextId; tmp = tmp & ~BIT(ky); S.pc = DOWN }
	/* Exclusive given up for shared, for the job: by holdDir again in the code, as flock's own
	 * conversion is no more atomic, so an eviction may come between (`down`, then
	 * `flock_sh2`). */
	/* Down */
	:: d_step { S.pc == DOWN -> drop(ME, S.fdk, S.fdg); S.pc = FLOCK_SH2 }
	/* FlockSh2 */
	:: d_step { S.pc == FLOCK_SH2 && NOEX(S.fdk, S.fdg) ->
		add(ME, S.fdk, S.fdg, 0); S.pc = (DOWNRECHECK -> SAME : ASSUME) }
	/* The mutant: what it made is taken to be there. */
	/* Assume */
	:: d_step { S.pc == ASSUME ->
		ky = S.key;
		S.held = (dirOf[ky] != 0 -> dirOf[ky] : nextId); S.pc = USE }
	/* A job holding the outer volume leaves something at the inner lock's name: a symlink, a
	 * FIFO, anything. Not over a lock a job holds: that job's volume is inside this one's,
	 * which can rm -r it whatever a lock says, so that is outside what any protocol here can
	 * keep. */
	/* Plant */
	:: d_step { S.pc == USE && S.key == OUTER && plants < MAXPLANT && FREE(INNER, lockIno[INNER]) ->
		plants++; planted = 1; lockIno[INNER] = 0 }
	/* The job's steps run on the path, then its end lets the lock go. */
	/* Use */
	:: d_step { S.pc == USE ->
		drop(ME, S.fdk, S.fdg); S.fdk = 0; S.fdg = 0; S.held = 0; S.pc = GC_LOCK }

	/* evict.run, at the job's end, under gc.lock, non-blocking. Next1's choice of the next
	 * job's key: key 0 (or the end), then key 1. */

	/* GcLock */
	:: d_step { S.pc == GC_LOCK && gc == 0 ->
		gc = BIT(ME); S.todo = (1 << NK) - 1; S.pc = GC_DEAD }
	:: d_step { S.pc == GC_LOCK && gc != 0 -> gv = S.round + 1; begin(ME, gv, 0) }
	:: d_step { S.pc == GC_LOCK && gc != 0 && NK > 1 && !PAST(S.round + 1) ->
		gv = S.round + 1; begin(ME, gv, 1) }
	/* removeDead: the filesystem synced first, as the runner that renamed a tree there may have
	 * died before its own sync (TLC found the other order: another runner's pass deleted from a
	 * rename a crash then lost, and the name came back on a tree half gone). The filesystem,
	 * not the area's directory: a volume came from a directory no one here can name (TLC again,
	 * in 25 states). Then one tree at a time, a deadline anywhere, and one that will not go is
	 * passed over. */
	/* GcDead: no live tree */
	:: d_step { S.pc == GC_DEAD && !ANYLIVE ->
		cn = 0;
		for (ix : 1 .. NID - 1) { cn = cn || dp[ix] }
		if
		:: cn && !STUCKGOES -> stopped = 1; S.pc = GC_END
		:: else -> S.pc = GC_NEXT
		fi }
	/* GcDead: a live tree. The sync first, when one is owed; else the least live tree, three
	 * ways. */
	:: atomic { S.pc == GC_DEAD && ANYLIVE ->
		d_step {
			cn = 0;
			for (ix : 1 .. NID - 1) { cn = cn || (dp[ix] && (!dsynced[ix] || (SYNCFS && !dsrc[ix]))) }
			cb = (SYNCRENAME && cn -> 3 : 0)
		};
		if
		:: cb == 3
		:: cb == 0 -> cb = 0
		:: cb == 0 && stucks < MAXSTUCK -> cb = 1
		:: cb == 0 -> cb = 2
		fi;
		skip; /* an if, a do or pick() may not end in a d_step */
		d_step {
			if
			:: cb == 3 ->
				for (ix : 1 .. NID - 1) {
					if
					:: dp[ix] -> dsynced[ix] = 1; dsrc[ix] = SYNCFS || !ISVOL(dkey[ix]) || dsrc[ix]
					:: else
					fi
				}
			:: else ->
				leastLive();
				if
				:: cb == 0 && HAS(half, dx) -> delDead(dx)
				:: cb == 0 && !HAS(half, dx) -> half = half | BIT(dx)
				:: cb == 1 -> stucks++; dstuck[dx] = 1
				:: cb == 2 -> S.pc = GC_NEXT
				fi
			fi } }
	/* GcEnd */
	:: d_step { S.pc == GC_END -> gc = 0; gv = S.round + 1; begin(ME, gv, 0) }
	:: d_step { S.pc == GC_END && NK > 1 && !PAST(S.round + 1) ->
		gc = 0; gv = S.round + 1; begin(ME, gv, 1) }
	/* One key: a stray `.tmp-` under its free lock, a stray lock file, or the entry evicted,
	 * which any entry here may be, but the volume inside a volume: the walk does not look in
	 * there, and it goes with the outer. */
	/* GcNext, the keys done */
	:: d_step { S.pc == GC_NEXT && S.todo == 0 -> gc = 0; gv = S.round + 1; begin(ME, gv, 0) }
	:: d_step { S.pc == GC_NEXT && S.todo == 0 && NK > 1 && !PAST(S.round + 1) ->
		gc = 0; gv = S.round + 1; begin(ME, gv, 1) }
	/* GcNext, the least key left: passed over, or evicted when there is something there. */
	:: d_step { S.pc == GC_NEXT && S.todo != 0 ->
		ky = (HAS(S.todo, 0) -> 0 : (HAS(S.todo, 1) -> 1 : 2));
		S.todo = S.todo & ~BIT(ky) }
	:: d_step { S.pc == GC_NEXT && S.todo != 0 &&
	            !((lockIno[(HAS(S.todo, 0) -> 0 : (HAS(S.todo, 1) -> 1 : 2))] == 0 &&
	               dirOf[(HAS(S.todo, 0) -> 0 : (HAS(S.todo, 1) -> 1 : 2))] == 0) ||
	              ((HAS(S.todo, 0) -> 0 : (HAS(S.todo, 1) -> 1 : 2)) == INNER && dirOf[OUTER] != 0)) ->
		ky = (HAS(S.todo, 0) -> 0 : (HAS(S.todo, 1) -> 1 : 2));
		S.todo = S.todo & ~BIT(ky); S.evk = ky; S.pc = EV_OPEN }
	/* The lock file opened by name, none: nothing to do. */
	/* EvOpen */
	:: d_step { S.pc == EV_OPEN ->
		ky = S.evk;
		if
		:: lockIno[ky] == 0 -> S.pc = GC_NEXT
		:: else -> S.fdk = ky; S.fdg = lockIno[ky]; S.pc = (EVLOCKS -> EV_FLOCK : EV_INNER)
		fi }
	/* LOCK_EX | LOCK_NB: a job holding it keeps it. */
	/* EvFlock */
	:: d_step { S.pc == EV_FLOCK ->
		if
		:: FREE(S.fdk, S.fdg) -> add(ME, S.fdk, S.fdg, 1); S.pc = EV_SAME
		:: else -> evFail()
		fi }
	/* EvSame */
	:: d_step { S.pc == EV_SAME ->
		if
		:: EVRECHECK && lockIno[S.evk] != S.fdg -> drop(ME, S.fdk, S.fdg); evFail()
		:: else -> S.pc = EV_INNER
		fi }
	/* A dead maker's tree goes here too: the lock is free, so it is no one's. innerLock: the
	 * lock of the entry that may be inside this one, made if there is none, so a job starting
	 * now waits and then finds its path gone. What was planted there is removed first. The
	 * mutant gives up. */
	/* EvInner */
	:: d_step { S.pc == EV_INNER ->
		ky = S.evk;
		tmp = tmp & ~BIT(ky);
		if
		:: ky == OUTER && planted && !CLEARPLANT -> pinned = 1; dropMine(ME); evFail()
		:: ky == OUTER && !(planted && !CLEARPLANT) && INNERLOCK ->
			planted = 0;
			if
			:: lockIno[INNER] == 0 ->
				fresh(INNER); add(ME, INNER, lockIno[INNER], 1);
				S.fd2k = INNER; S.fd2g = lockIno[INNER]; S.pc = EV_RENAME
			:: lockIno[INNER] != 0 && FREE(INNER, lockIno[INNER]) ->
				add(ME, INNER, lockIno[INNER], 1);
				S.fd2k = INNER; S.fd2g = lockIno[INNER]; S.pc = EV_RENAME
			:: else -> dropMine(ME); evFail()
			fi
		:: else -> S.pc = EV_RENAME
		fi }
	/* The rename to `.dead-<n>`. What is inside goes with it: the inner entry's directory and
	 * lock file. The mutant deletes first. */
	/* EvRename */
	:: d_step { S.pc == EV_RENAME ->
		ky = S.evk; dx = dirOf[ky];
		if
		:: dx == 0 -> S.pc = EV_UNLINK
		:: dx != 0 && !RENAMEFIRST && !HAS(half, dx) -> half = half | BIT(dx)
		:: else ->
			gv = (ky == OUTER -> dirOf[INNER] : 0);
			dirOf[ky] = 0;
			if
			:: ky == OUTER -> dirOf[INNER] = 0; lockIno[INNER] = 0
			:: else
			fi;
			addDead(dx, ky);
			if
			:: gv != 0 -> addDead(gv, ky)
			:: else
			fi;
			S.pc = EV_SYNC
		fi }
	/* syncDirOf, both directories: where it went and where it came from. */
	/* EvSync */
	:: d_step { S.pc == EV_SYNC ->
		if
		:: SYNCRENAME ->
			for (ix : 1 .. NID - 1) {
				if
				:: dp[ix] -> dsynced[ix] = 1; dsrc[ix] = 1
				:: else
				fi
			}
		:: else
		fi;
		S.pc = EV_UNLINK }
	/* `forget`: the lock file's path gone, then every lock let go, so a job that waited finds
	 * no file at that path. */
	/* EvUnlink */
	:: d_step { S.pc == EV_UNLINK ->
		ky = S.evk;
		if
		:: lockIno[ky] == S.fdg -> lockIno[ky] = 0
		:: else
		fi;
		dropMine(ME); S.fdk = 0; S.fdg = 0; S.fd2k = 0; S.fd2g = 0; S.pc = GC_NEXT }
	fi;
	d_step { check() } }
	od
}

/* What happens to the processes. */
/* Crash(q), Env's (StoreLockingModel.pml says why). */
inline crash(q) {
	d_step { NP > (q) && crashes < MAXCRASH && st[q].pc != DONE && st[q].pc != CRASHED ->
		crashes++;
		idle(q); st[q].pc = CRASHED;
		dropMine(q);
		gc = gc & ~BIT(q) }
}

/* Crash, MachineCrash and Next's step of a terminated system; as StoreLockingModel.pml's Env. */
proctype Env() {
end:
	do
	:: atomic {
	if
	:: crash(0)
	:: crash(1)
	:: crash(2)
	/* The machine dies: every process, and a rename to a dead name no sync covered, whose tree
	 * comes back under its name with whatever was deleted of it. Lock files are files: they
	 * stay. A published tree was synced before its rename (ensure), a volume has no such
	 * promise, and neither is modelled further here: StoreLockingModel.pml has the data's
	 * order, and the store's crash test the disk's. The processes start over. */
	/* MachineCrash: cb := back \in SUBSET cm, a dead tree at a time, then each runner's key. */
	:: atomic { mcrashes < MC ->
		d_step {
			cm = 0;
			for (ix : 1 .. NID - 1) {
				if
				:: dp[ix] && !dsrc[ix] && dirOf[dkey[ix]] == 0 -> cm = cm | BIT(ix)
				:: else
				fi
			}
			cd = 1
		};
		do
		:: cm == 0 -> break
		:: cm != 0 && HAS(cm, cd) -> cb = cb | BIT(cd); cm = cm & ~BIT(cd); cd++
		:: cm != 0 && HAS(cm, cd) -> cm = cm & ~BIT(cd); cd++
		:: cm != 0 && !HAS(cm, cd) -> cd++
		od;
		select(ck0 : 0 .. NK - 1);
		if :: NP > 1 -> select(ck1 : 0 .. NK - 1) :: else fi;
		if :: NP > 2 -> select(ck2 : 0 .. NK - 1) :: else fi;
		skip; /* an if, a do or pick() may not end in a d_step */
		d_step {
			mcrashes++;
			/* dirOf[k]: the least of back with key k, if any */
			for (ky : 0 .. NK - 1) {
				dx = NID; bestRank = 2147483647;
				for (ix : 1 .. NID - 1) {
					if
					:: HAS(cb, ix) && dkey[ix] == ky && RANK(ix) < bestRank -> dx = ix; bestRank = RANK(ix)
					:: else
					fi
				}
				if
				:: dx != NID -> dirOf[ky] = dx
				:: else
				fi
			}
			for (ix : 1 .. NID - 1) {
				if
				:: HAS(cb, ix) -> delDead(ix)
				:: else
				fi
			}
			for (ix : 0 .. NP * NK - 1) { lk[ix] = 0; lkx[ix] = 0 }
			gc = 0;
			begin(0, ROUNDS, ck0);
			if :: NP > 1 -> begin(1, ROUNDS, ck1) :: else fi;
			if :: NP > 2 -> begin(2, ROUNDS, ck2) :: else fi } }
#ifdef LIVENESS
	/* The stutter (StoreLockingModel.pml says why). */
	:: planted || !planted -> skip
#else
	:: atomic { TERMINATED -> skip }
#endif
	fi;
	d_step { check() } }
	od
}

/* Liveness: no job waits for ever, and what a collect finds dead goes. */
#ifdef LTL_AllEnd
ltl AllEnd { <> TERMINATED }
#endif

init {
	atomic {
		assert(NP <= 3 && NK <= 3 && ROUNDS <= 3 && MC <= 1);
		select(ck0 : 0 .. NK - 1);
		if :: NP > 1 -> select(ck1 : 0 .. NK - 1) :: else fi;
		if :: NP > 2 -> select(ck2 : 0 .. NK - 1) :: else fi;
		skip; /* an if, a do or pick() may not end in a d_step */
		d_step {
			begin(0, 1, ck0);
			if :: NP > 1 -> begin(1, 1, ck1) :: else fi;
			if :: NP > 2 -> begin(2, 1, ck2) :: else fi;
			check()
		};
		for (ix : 0 .. NP - 1) { run Runner() }
		run Env()
	}
}
