/*
 * The native layer store's deferred sync (runner/src/native/Store.zig, `publishTimed`,
 * `settlePending`, `readEntry`; Backend.zig, `deinit`; docs/native-backend.md, "A job's last layer
 * is made durable after its result"). A publish does not wait for its layer's data: it renames the
 * entry in with a meta that says `pending` and names the boot (the kernel's boot_id). The job
 * makes the previous layer durable when it publishes the next one, and the last at its end, after
 * its result was reported: the data synced, then the meta written again as durable (meta.new,
 * fsynced, renamed over meta, its directory fsynced). SPIN checks it (proofs/README.md, "The
 * deferred sync").
 *
 * StoreLockingModel.pml models the locking and an entry that is durable when it is renamed in;
 * this model models what that one does not, the entry that is not: one runner's job a process, its
 * entries its own (no key contention: that is StoreLockingModel.pml's). A machine crash keeps the
 * data that was synced and the meta file that was committed, and loses any rename no directory
 * sync covered. Within a boot, write-back may lose a pending layer's data (EIO, the pages then
 * clean and dropped: WbLoss); the writer's settle finds out (the job's descriptor), refuses the
 * layer at once whoever holds it, and no other job may take a pending layer at all (OwnerOnly): a
 * runner killed before its settle leaves one nobody vouches for, and `collect` evicts it when no
 * job holds it. Readers are other jobs: they hold what they open.
 *
 * The ends' settles may share one syncfs (BatchAtEnd; Store.settleEnd): a job's end joins the
 * batch being gathered (JoinBatch), the batch's syncfs begins for those that joined (BatchStart,
 * one batch at a time, and a job may join the next while it runs), and ends (BatchEnd): it fails
 * if any layer of the batch lost its data or the disk fails it, and then every job of the batch
 * poisons its layer, as SettleD's failure does; it succeeds only with every layer's data on disk,
 * and each job then writes its own durable meta (SettleM, SettleC). That the settle descriptor
 * reports what each job's own would (it took the superblock's error state no later than any job's,
 * Store.end_batch) is what the model's syncfs relies on, as SettleD relies on the job's
 * descriptor.
 *
 * It was written first as a TLA+ module, StoreDeferred.tla, and ported here action for action; the
 * module went once SPIN alone checked it (git show 9394a58e:proofs/tla/StoreDeferred.tla). "The
 * module" below means this model as that module defined it: its actions, constants and fairness.
 * Each action is one atomic step of SPIN's, under the action's name, with what it stands for in
 * the code in the comment above it.
 *
 * A configuration (StoreDeferred*.pml, written from the .cfg of the same name by cfg.py) defines
 * the constants and the invariants it checks, then includes this file:
 *   NP NR NS MC MAXRCRASH MAXWERR      |Procs|, |Readers|, Steps, MachineCrashes,
 *                                      MaxRunnerCrashes, MaxWriteErrors
 *   SYNCBEFORE CHECKBOOT OWNERONLY POISON SETTLEEND BATCHEND BATCHFIRST
 *                                      SyncBeforeMark, CheckBoot, OwnerOnly, PoisonOnFail,
 *                                      SettleAtEnd, BatchAtEnd, BatchSyncFirst: 0 or 1
 *   CHK_<Invariant>                    one for each invariant the .cfg lists
 *
 * The module's values, encoded:
 *   Procs      0 .. NP-1; runner q is SPIN's process q+1, Env NP+1. Readers 0 .. NR-1.
 *   Ents       <<q, i>> is the index q*NS + i-1; a set of entries (held, evicted, promised) a bit
 *              mask. cur[q] is the index plus 1, 0 for <<>>.
 *   strings    pc, meta and tree are the numbers below ("whole" 0, "broken" 1).
 *   inb, flying  sets of Procs, bit masks.
 *
 * The module's Spec has no fairness and no temporal property, so the processes only group the
 * actions: runner q's are Proc(q) (RunnerCrash among them, as the module has it), Env's the rest
 * (WbLoss, CollectOrphan, the readers', BatchStart, BatchEnd, MachineCrash, and Next's step of an
 * ended system). As in
 * the other ports, a process's loop is one atomic: an if whose options are the actions, then
 * check() once; the choices MachineCrash makes are in cb and cm, 0 in every stored state, and the
 * temporaries are hidden. SPIN's states are the module's and one more, its first.
 */

#define NE (NP * NS)
#define BIT(x) (1 << (x))
#define HAS(s, x) (((s) >> (x)) & 1)

/* pc */
#define STEP 0
#define SETTLE_D 1
#define SETTLE_M 2
#define SETTLE_C 3
#define DIRSYNC 4
#define DONE 5
#define BATCH 6
/* meta */
#define M_NONE 0
#define M_PENDING 1
#define M_DURABLE 2

/* The module's constants (the configuration's defines, above):
 *   Procs             the runners
 *   Readers           other jobs, which open and hold layers
 *   MaxRunnerCrashes  runners killed between two steps (0 or 1)
 *   Steps             layers a job publishes, one a step
 *   MachineCrashes    machine crashes, 0 or 1
 *   MaxWriteErrors    deferred syncs the disk fails
 *   SyncBeforeMark    the mark durable is written after the data's fsyncs (the fix)
 *   CheckBoot         a pending mark of another boot or mount is refused
 *   OwnerOnly         only the publishing job takes its pending layer (the fix)
 *   PoisonOnFail      a failed settle refuses the layer at once, whoever holds it (the fix)
 *   SettleAtEnd       the job's end makes its last layer durable
 *   BatchAtEnd        the ends' settles share a batch's syncfs
 *   BatchSyncFirst    a batch's jobs are marked durable after its syncfs (the fix)
 *
 * Its variables, declared here:
 *   pc        each runner: "step", "settle_d", "settle_m", "settle_c", "dirsync", "done", "batch"
 *   cur       the layer of the runner's job not yet durable, <<>> for none
 *   vis       the entry is renamed into layers/ and not evicted
 *   linked    its rename is on disk (layers/ was fsynced after it)
 *   meta      what the meta file says: "none", "pending" or "durable"
 *   pboot     the boot a pending meta names
 *   mcommit   the durable meta is on disk
 *   ddata     the tree's data is on disk
 *   tree      what a read of the tree gives: "whole" or "broken"
 *   boot      the machine's boot id, as a number
 *   poisoned  the layer's meta was renamed away: no lookup takes it
 *   held      each reader's layers
 *   alive     the runner has not been killed
 *   badHold   ghost: a reader took a layer whose tree was not whole
 *   evicted   ghost: an entry taken out after a failed sync
 *   promised  ghost: the entries of jobs whose end has finished
 *   inb       the runners whose ends joined the batch not yet syncing
 *   flying    the runners of the batch whose syncfs runs */
byte pc[NP];
byte cur[NP];
bit vis[NE];
bit linked[NE];
byte meta[NE];
byte pboot[NE];
bit mcommit[NE];
bit ddata[NE];
bit broken[NE];
byte boot;
byte werrors;
bit poisoned[NE];
byte held[NR];
bit alive[NP];
byte rcrashes;
bit badHold;
byte evicted;
byte promised;
byte inb;
byte flying;

/* MachineCrash's choices (lost, kept) and the entry it is at; 0 in every stored state. */
byte cb, cm, cd;

#ifdef NOHIDDEN
#define HIDDEN
#else
#define HIDDEN hidden
#endif
HIDDEN byte ix, jx, dx, cn;
HIDDEN byte TypeOK, NoWrongValid, NoLostPublish, MarkedHasData;

#define ME (_pid - 1)
#define E (cur[ME] - 1)
/* Settling */
#define SETTLING (SYNCBEFORE -> SETTLE_D : SETTLE_M)
#define HELDBY(e) (HAS(held[0], e) || (NR > 1 && HAS(held[NR - 1], e)))
/* A runner's own: its job's layer not yet durable, if it is still alive. */
#define OWNED(e) ((alive[0] && cur[0] == (e) + 1) || (NP > 1 && alive[NP - 1] && cur[NP - 1] == (e) + 1))
/* What another job's lookup takes (`open`): published, not poisoned, and durable, or pending in
 * this boot (and this mount) where the pending is not refused to jobs other than the writer
 * (OwnerOnly). */
#define OTHERLOOKUP(e) (vis[e] && !poisoned[e] && (meta[e] == M_DURABLE || \
                        (meta[e] == M_PENDING && !OWNERONLY && (!CHECKBOOT || pboot[e] == boot))))
/* What `open` returns for the layer's own job (readEntry): the same plus its own pending. After a
 * boot every pending layer names a boot that has ended. Used by the lookups after a crash, as
 * OtherLookup is. */
#define USABLE(e) (vis[e] && !poisoned[e] && (meta[e] == M_DURABLE || \
                   (meta[e] == M_PENDING && (!CHECKBOOT || pboot[e] == boot))))
#define TERMINATED (pc[0] == DONE && (NP < 2 || pc[NP - 1] == DONE))
/* BatchEnd's: every live runner of the batch waits for it; a runner of it whose layer's tree is
 * broken. */
#define ATBATCH(q) (!HAS(flying, q) || !alive[q] || pc[q] == BATCH)
#define ALLATBATCH (ATBATCH(0) && (NP < 2 || ATBATCH(NP - 1)))
#define BRK(q) (HAS(flying, q) && broken[cur[q] - 1])
#define ANYBROKEN (BRK(0) || (NP > 1 && BRK(NP - 1)))

inline check() {
#ifdef CHK_TypeOK
	TypeOK = 1;
	for (ix : 0 .. NP - 1) { TypeOK = TypeOK && pc[ix] <= BATCH }
	for (ix : 0 .. NE - 1) { TypeOK = TypeOK && meta[ix] <= M_DURABLE }
	assert(TypeOK);
#endif
/* No lookup of a job other than the writer takes, at any instant, a layer whose tree is not whole;
 * and the writer's own is whole or its settle will find out (its pending layer with a broken tree
 * is not a durable one's parent: SettleD cannot pass over it). */
#ifdef CHK_NoWrongValid
	NoWrongValid = !badHold;
	for (ix : 0 .. NE - 1) {
		NoWrongValid = NoWrongValid && (!OTHERLOOKUP(ix) || !broken[ix]) &&
			(!(USABLE(ix) && meta[ix] == M_DURABLE) || !broken[ix])
	}
	assert(NoWrongValid);
#endif
/* The guarantee after a job's end has finished: its layers survive any crash that follows, unless a
 * failed sync evicted one. (Between the result and the end's sync they may not: a clean miss.) */
#ifdef CHK_NoLostPublish
	NoLostPublish = 1;
	for (ix : 0 .. NE - 1) {
		NoLostPublish = NoLostPublish && (!HAS(promised, ix) || HAS(evicted, ix) || poisoned[ix] || USABLE(ix))
	}
	assert(NoLostPublish);
#endif
/* A durable mark is on disk only with its data. */
#ifdef CHK_MarkedHasData
	MarkedHasData = 1;
	for (ix : 0 .. NE - 1) { MarkedHasData = MarkedHasData && (!(mcommit[ix] && meta[ix] == M_DURABLE) || ddata[ix]) }
	assert(MarkedHasData);
#endif
	cb = 0; cm = 0; cd = 0;
	ix = 0; jx = 0; dx = 0; cn = 0;
	TypeOK = 0; NoWrongValid = 0; NoLostPublish = 0; MarkedHasData = 0
}

/* ------------------------------------------------------------------------------------------- */

/* Runner ME: Proc(ME). */
proctype Runner() {
	do
	:: atomic {
	if
	/* The job's next step, the previous layer made durable first (the data's sync, then the
	 * mark; a failure of the sync poisons it and the job goes on uncached). After the last
	 * publish, the job's result is reported (nothing to model) and its end makes the last layer
	 * durable: or does not, in the mutant. */
	/* The entries of p's job made so far, by step: the next is Done(p) + 1. */
	/* Step: cn := Done(ME) */
	:: d_step { pc[ME] == STEP && alive[ME] ->
		cn = 0;
		for (ix : 0 .. NS - 1) { cn = cn + (meta[ME * NS + ix] != M_NONE) }
		if
		:: cn < NS && cur[ME] != 0 -> pc[ME] = SETTLING
		:: cn < NS && cur[ME] == 0 ->
			/* publishTimed: the entry renamed in, pending, naming this boot */
			dx = ME * NS + cn;
			vis[dx] = 1; meta[dx] = M_PENDING; pboot[dx] = boot; cur[ME] = dx + 1
		:: cn >= NS && cur[ME] != 0 && SETTLEEND && BATCHEND ->
			/* JoinBatch: the end's settle waits for a batch's syncfs (or, the mutant,
			 * marks first) */
			inb = inb | BIT(ME); pc[ME] = (BATCHFIRST -> BATCH : SETTLE_M)
		:: cn >= NS && !(cur[ME] != 0 && SETTLEEND && BATCHEND) ->
			pc[ME] = (cur[ME] != 0 && SETTLEEND -> SETTLING : DIRSYNC)
		fi }
	/* The data synced through the job's descriptor, which reports a loss of the layer's pages
	 * (WbLoss) or a failed write. A failure poisons the layer at once (the meta renamed away);
	 * a layer no reader holds is also evicted by the end (`dropUnsynced`), one held waits. */
	/* SettleD: the data synced */
	:: d_step { pc[ME] == SETTLE_D && alive[ME] && !broken[E] ->
		assert(cur[ME] != 0);
		ddata[E] = 1;
		if
		:: SYNCBEFORE -> pc[ME] = SETTLE_M
		:: else -> pc[ME] = STEP; cur[ME] = 0
		fi }
	/* SettleD: the sync fails */
	:: d_step { pc[ME] == SETTLE_D && alive[ME] && (broken[E] || werrors < MAXWERR) ->
		assert(cur[ME] != 0);
		dx = E;
		if
		:: !broken[dx] -> werrors++
		:: else
		fi;
		poisoned[dx] = POISON || poisoned[dx];
		vis[dx] = HELDBY(dx);
		if
		:: !HELDBY(dx) -> evicted = evicted | BIT(dx)
		:: else
		fi;
		cur[ME] = 0; pc[ME] = STEP }
	/* meta.new written with `durable`, fsynced, and renamed over meta: in the page cache at
	 * once, on disk once the directory is synced (SettleC). */
	/* SettleM */
	:: d_step { pc[ME] == SETTLE_M && alive[ME] -> meta[E] = M_DURABLE; pc[ME] = SETTLE_C }
	/* The entry's directory fsynced: the durable meta is on disk. (The mutants' data sync comes
	 * after: SettleD's, or the batch's.) */
	/* SettleC */
	:: d_step { pc[ME] == SETTLE_C && alive[ME] ->
		mcommit[E] = 1;
		if
		:: SYNCBEFORE && HAS(inb | flying, ME) -> pc[ME] = BATCH
		:: SYNCBEFORE && !HAS(inb | flying, ME) -> pc[ME] = STEP; cur[ME] = 0
		:: else -> pc[ME] = SETTLE_D
		fi }
	/* syncLayers: layers/ fsynced, every rename so far on disk. The job's end has finished: its
	 * layers are promised. */
	/* DirSync */
	:: d_step { pc[ME] == DIRSYNC && alive[ME] ->
		for (ix : 0 .. NE - 1) {
			if
			:: vis[ix] ->
				linked[ix] = 1;
				if
				:: ix / NS == ME -> promised = promised | BIT(ix)
				:: else
				fi
			:: else
			fi
		}
		pc[ME] = DONE }
	/* The runner is killed between two steps: its layer stays pending, with no one to settle or
	 * refuse it. */
	/* RunnerCrash */
	:: d_step { rcrashes < MAXRCRASH && alive[ME] && pc[ME] != DONE ->
		alive[ME] = 0; rcrashes++; pc[ME] = DONE }
	fi;
	d_step { check() } }
	od
}

/* `collect` (and `open`, for a poisoned one): a layer pending or poisoned that no job holds and no
 * live runner owns is taken out. */
/* Within a boot, a pending layer's write-back fails and its pages are dropped clean: later reads
 * come from the disk (zeros). Only before its data is synced. */
/* WbLoss(e) and CollectOrphan(e) */
#define ENT(e) \
	:: d_step { NE > (e) && vis[e] && meta[e] == M_PENDING && !ddata[e] && !broken[e] -> broken[e] = 1 } \
	:: d_step { NE > (e) && vis[e] && !OWNED(e) && ((meta[e] == M_PENDING && OWNERONLY) || poisoned[e]) && \
	            !HELDBY(e) -> vis[e] = 0; evicted = evicted | BIT(e) }
/* ReaderOpen(r, e) and ReaderRelease(r, e) */
#define READ(r, e) \
	:: d_step { NR > (r) && NE > (e) && OTHERLOOKUP(e) -> \
		held[r] = held[r] | BIT(e); badHold = badHold || broken[e] } \
	:: d_step { NR > (r) && NE > (e) && HAS(held[r], e) -> held[r] = held[r] & ~BIT(e) }

proctype Env() {
end:
	do
	:: atomic {
	if
	ENT(0) ENT(1) ENT(2) ENT(3)
	READ(0, 0) READ(0, 1) READ(0, 2) READ(0, 3)
	READ(1, 0) READ(1, 1) READ(1, 2) READ(1, 3)
	/* The batch's syncfs begins, for the runners that joined it: one at a time, and a runner
	 * that joins now waits for the next. */
	/* BatchStart: the batch's syncfs begins, for the runners that joined it. */
	:: d_step { flying == 0 && inb != 0 -> flying = inb; inb = 0 }
	/* The batch's syncfs ends, once every live runner of it waits. It fails if any of its
	 * layers lost its data, or the disk fails it: then each live runner of it poisons its
	 * layer, as SettleD does. Or it succeeds, every layer's data on disk, and each runner
	 * writes its durable meta (the mutant's was written already). A killed runner's layer stays
	 * pending, its data synced or not. */
	/* BatchEnd: the syncfs succeeds, every layer of the batch's data on disk. */
	:: d_step { flying != 0 && ALLATBATCH && !ANYBROKEN ->
		for (ix : 0 .. NP - 1) {
			if
			:: HAS(flying, ix) ->
				ddata[cur[ix] - 1] = 1;
				if
				:: alive[ix] && BATCHFIRST -> pc[ix] = SETTLE_M
				:: alive[ix] && !BATCHFIRST -> pc[ix] = STEP; cur[ix] = 0
				:: else
				fi
			:: else
			fi
		}
		flying = 0;
		ix = 0 }
	/* BatchEnd: the syncfs fails, and every live runner of the batch poisons its layer. */
	:: d_step { flying != 0 && ALLATBATCH && (ANYBROKEN || werrors < MAXWERR) ->
		if
		:: !ANYBROKEN -> werrors++
		:: else
		fi;
		for (ix : 0 .. NP - 1) {
			if
			:: HAS(flying, ix) && alive[ix] ->
				dx = cur[ix] - 1;
				poisoned[dx] = POISON || poisoned[dx];
				vis[dx] = HELDBY(dx);
				if
				:: !HELDBY(dx) -> evicted = evicted | BIT(dx)
				:: else
				fi;
				cur[ix] = 0; pc[ix] = STEP
			:: else
			fi
		}
		flying = 0;
		ix = 0 }
	/* The machine dies. A rename no directory sync covered may be lost (a miss). The tree is
	 * what was synced; the meta is the committed one, or a durable one not yet committed when
	 * the kernel kept it; a pending meta stays and names a boot that has ended. Every runner
	 * and reader is gone: the first job of the next boot is the lookups the invariants stand
	 * for. */
	/* MachineCrash: cb := lost, cm := kept, one entry at a time. */
	:: boot < MC ->
		do
		:: cd == NE -> break
		:: cd < NE && vis[cd] && !linked[cd] -> cb = cb | BIT(cd); cd++
		:: cd < NE -> cd++
		od;
		cd = 0;
		do
		:: cd == NE -> break
		:: cd < NE && meta[cd] == M_DURABLE && !mcommit[cd] -> cm = cm | BIT(cd); cd++
		:: cd < NE -> cd++
		od;
		skip; /* an if, a do or pick() may not end in a d_step */
		d_step {
			boot++;
			for (ix : 0 .. NE - 1) {
				vis[ix] = vis[ix] && !HAS(cb, ix);
				if
				:: meta[ix] == M_DURABLE && !mcommit[ix] && !HAS(cm, ix) -> meta[ix] = M_PENDING
				:: else
				fi;
				broken[ix] = (ddata[ix] -> broken[ix] : 1);
				mcommit[ix] = mcommit[ix] || meta[ix] == M_DURABLE
			}
			for (ix : 0 .. NP - 1) { pc[ix] = DONE; cur[ix] = 0; alive[ix] = 0 }
			inb = 0; flying = 0;
			for (ix : 0 .. NR - 1) { held[ix] = 0 }
			ix = 0 /* a d_step may not end in a loop, whose exit is a jump out of it */
		}
#ifdef LIVENESS
	/* The stutter (StoreLockingModel.pml says why). */
	:: badHold || !badHold -> skip
#else
	:: TERMINATED && boot == MC -> skip
#endif
	fi;
	d_step { check() } }
	od
}

init {
	atomic {
		assert(NP <= 2 && NR <= 2 && NE <= 4 && MC <= 1);
		d_step {
			for (ix : 0 .. NP - 1) { alive[ix] = 1 }
			check()
		};
		for (ix : 0 .. NP - 1) { run Runner() }
		run Env()
	}
}
