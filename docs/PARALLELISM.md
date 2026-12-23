# Cooperative execution capacity

Omnitest retains the project mutex, task prerequisites and FIFO card queue.
A command can use several concurrent tasks internally without starting two
controllers on the same checkout. Configure the local operator, not a remote
card:

```sh
omnitest set max_parallelism 10
omnitest config atlas parallelism 10
omnitest config atlas
```

The global maximum (1–64, default 64) is shared by ordinary manifest/card and
recipe workers in the **same local state directory**. Each project's width
(1–64, default 1, use `unset` to restore one) is frozen in new run records.
It cannot be changed while that project has an active campaign. Preparation
units reserve one slot. Test units atomically acquire all requested slots before
launch, wait without spending their execution deadline, and expose the granted
width as `OMNITEST_PARALLELISM`. Existing commands ignoring it remain valid;
a project using internal workers should explicitly cap them at this width.
Ordinary commands may use only part of their granted width; allocation is
conservative. A request exceeding the current cap is refused before execution.
Lowering global capacity never revokes running leases; admission accounts for
leases even above the new ceiling.

The slots are OS file locks, inherited by the launched command. A cooperating
runner that spawns independent owned process groups can forward the descriptors
listed in `OMNITEST_CAPACITY_FDS` (e.g. POSIX Python `pass_fds`) when starting
children; close, do not explicitly unlock them. This is not a security sandbox
or provider quota meter: an uncooperative command could create more processes
or API calls. Native adapter controllers have their own distinct ownership
protocol and are not yet enrolled in this ordinary-worker pool. Different
state directories/hosts do not share capacity. Do not mix old and new binaries
while relying on a global limit because old workers do not hold these leases.

The report records the attempt width and capacity wait time (included in the
total duration). Existing approved plans and queued predecessor relationships are
not rewritten, and setting capacity never authorizes or reruns a plan.


## Recipe capacity preflight

A generic recipe may declare an optional integer `required_parallelism`
(1–64) in the recipe object, independently of `parameters`. This declares the
minimum acceptable worker grant, not an instruction to raise local capacity.

Omnitest verifies the operator's configured project width and global cap before
running the preparation command, and rechecks them before approving any
prepared plan. A mismatch is refused with all three widths and the local
configuration command, before submission or authorization of a paid run.
Interactive review always shows project width and global cap. Recipes without
the declaration remain compatible; their own runner is responsible for
enforcing any internal requirements, and capacity is not inferred from arbitrary
recipe parameters. A declaration reserves no slots: admission still occurs at
execution time.
