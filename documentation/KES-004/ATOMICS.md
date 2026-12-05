# Kestrel — Understanding the Atomic Coordinated-Start Concurrency Test

**Project:** Kestrel  
**Work package:** KES-004 / WP-02.4  
**Language:** C11 + POSIX Threads  
**Source:** `tests/test_topology_concurrent.c`  
**Topics:** Threads, shared memory, pointers, atomics, race conditions, synchronization, stress testing, memory ownership, sanitizers

#Kestrel #SystemsProgramming #C11 #Concurrency #Atomics #Pthreads

---

## 1. The Big Picture — What Was I Trying to Test?

Kestrel is a heterogeneous neural-network systems runtime written in C.

One of its components is the **topology builder**.

Eventually, the topology builder will collect information about physical devices, execution targets, backend instances, memory spaces, and their relationships.

Before implementing that functionality, I needed to establish a reliable lifecycle for the builder.

A fundamental design rule was:

> At any given moment, only one active topology builder may exist within the process.

For example, imagine two threads independently executing:

```
kestrel_topology_builder_create(&builder);
```

Both threads should not successfully create independent live builders.

The expected outcome is:

|Thread|Result|
|---|---|
|Thread A|`KESTREL_STATUS_SUCCESS`|
|Thread B|`KESTREL_STATUS_INVALID_STATE`|

Or the reverse.

**It doesn't matter which thread succeeds. What matters is that exactly one succeeds.**

The losing thread's builder pointer must remain `NULL`.

The successful builder must remain alive until explicitly destroyed.

After destruction, a new builder should be creatable again.

These are the properties our concurrency test verifies.

---

## 2. What Protects the Builder in Production?

Inside Kestrel's topology implementation, the lifecycle uses a process-wide atomic Boolean.

Conceptually:

```
static atomic_bool is_builder_active = false;
```

This variable represents whether a topology builder is currently active.

- `false` means no builder currently owns the reservation.
    
- `true` means a builder has already claimed it.
    

When a thread attempts builder creation, Kestrel uses an atomic compare-and-exchange operation to claim the reservation.

We used:

```
atomic_compare_exchange_strong()
```

The operation checks whether the reservation is still available and, if it is, attempts to change it from `false` to `true` atomically.

An atomic operation is indivisible from the perspective of competing threads: they cannot both successfully claim the same initially available reservation.

One thread wins.

The other discovers that the reservation is already held.

When the winning builder is destroyed, the reservation is released.

**The concurrency test exists to verify that Kestrel actually behaves according to this design.**

The atomic reservation is part of Kestrel's production implementation. The starting gate discussed later is test-only synchronization.

---

## 3. Stage A vs. Stage B — Why Did We Need Two Tests?

### Stage A: Uncoordinated Threads

Originally, the test used:

```
pthread_create(&thread_a, NULL, worker_func, &data_a);
pthread_create(&thread_b, NULL, worker_func, &data_b);
```

Each worker immediately tried to create a topology builder.

We initially thought that creating two threads one after another meant both would necessarily attempt builder creation simultaneously.

But that assumption is incorrect.

**Creating a thread does not mean it waits until all the other threads have been created.**

The operating system schedules threads independently.

For example:

```
MAIN THREAD                 THREAD A              THREAD B
-----------                 --------              --------

pthread_create(A) --------> Starts

                            Calls builder_create()
                            SUCCESS

                            Returns

pthread_create(B) -------------------------------> Starts

                                                    Calls builder_create()
                                                    INVALID_STATE

                                                    Returns
```

Notice what happened.

Thread A successfully created the builder before Thread B even started.

Thread B was correctly rejected because A's builder remained alive.

The test passed, but there was no guarantee that both threads attempted the reservation at approximately the same time.

Stage A was still a meaningful multithreaded lifecycle test.

It verified that Kestrel's process-wide reservation remained held across thread boundaries and that cleanup and recovery worked repeatedly.

Its limitation was **uncontrolled contention timing**.

### Stage B: Coordinated Starting Gate

Stage B introduced a new rule:

> Neither worker may attempt builder creation until both workers have reached a shared starting point.

Conceptually:

```
Thread A arrives ------> WAIT
                            |
                            | Starting gate
                            |
Thread B arrives ------> OPEN GATE
                            |
                  +---------+---------+
                  |                   |
              Thread A            Thread B
                  |                   |
             builder_create()    builder_create()
                  |                   |
               SUCCESS           INVALID_STATE
```

The actual winner can be either worker.

This design increases the opportunity for the two threads to compete for the reservation during a similar scheduling window.

**Important:** Stage B does not mathematically guarantee simultaneous execution or overlapping compare-and-exchange instructions. The operating system still schedules both threads.

It is a stronger _controlled-contention test_, not a proof that their instructions execute at the exact same instant.

---

# PART I — THE OBJECTS IN MEMORY

## 4. How Many Threads Are Involved?

There are three execution contexts to think about:

**Main thread:** Executes `main()`, creates workers, coordinates error handling, joins the workers, verifies results, and performs cleanup.

**Worker A:** Runs `worker_func()` using `data_a`.

**Worker B:** Runs `worker_func()` using `data_b`.

The main thread is itself a thread.

When we create two additional pthreads, we have three threads participating in the experiment.

They share the same process address space, but each thread has its own execution flow and stack.

Sharing an address space does not mean all local variables automatically become the same object.

That distinction matters for understanding the following structures.

---

## 5. Understanding `worker_context`

The code defines:

```
typedef struct
{
    kestrel_topology_builder_t *builder;
    kestrel_status_t status;
    start_gate *gate;
} worker_context;
```

Each worker gets its own context.

Inside `main()`:

```
worker_context data_a = {0};
worker_context data_b = {0};
```

These are two separate objects.

Conceptually:

```
data_a                              data_b
--------------------                --------------------
builder = NULL                      builder = NULL
status  = 0                         status  = 0
gate    = ...                       gate    = ...
```

Why separate contexts?

Because both workers need somewhere to store the results of their own builder-creation attempts.

Thread A writes to:

```
data_a.status
data_a.builder
```

Thread B writes to:

```
data_b.status
data_b.builder
```

If we unnecessarily shared the same result fields, the workers could overwrite one another's results and introduce data races.

Therefore, each worker owns its own result storage.

But the `gate` pointer is different.

Both contexts intentionally point to the **same synchronization object**.

---

## 6. Understanding `start_gate`

The starting gate is defined as:

```
typedef struct
{
    atomic_int ready_count;
    atomic_bool go;
    atomic_bool abort;
} start_gate;
```

It contains three atomic variables.

|Field|Meaning|Initial value|
|---|---|---|
|`ready_count`|Number of workers that have reached the gate|`0`|
|`go`|Whether workers may proceed with builder creation|`false`|
|`abort`|Whether workers should cancel and exit|`false`|

### `ready_count`

Each worker announces its arrival by incrementing this counter once.

When the first worker arrives, the counter becomes 1.

When the second arrives, it becomes 2.

### `go`

This represents the starting gate opening.

Initially, it is false.

The second worker to arrive changes it to true.

The first worker, which has been waiting, can then proceed.

### `abort`

This allows the main thread to cancel the experiment.

For example, if Thread A starts but Thread B cannot be created, A must not wait forever for a nonexistent second worker.

Main sets `abort = true`, allowing A to stop waiting and exit.

---

## 7. Why Both Workers Point to the Same Gate

Inside the iteration:

```
start_gate test_gate;

worker_context data_a = {0};
worker_context data_b = {0};

data_a.gate = &test_gate;
data_b.gate = &test_gate;
```

The expression:

```
&test_gate
```

means the memory address of the gate object.

Both worker contexts receive that address.

Visualize this:

```
      data_a                       data_b
    +---------+                  +---------+
    | builder |                  | builder |
    | status  |                  | status  |
    | gate ---+----+       +-----+--- gate |
    +---------+    |       |     +---------+
                   |       |
                   v       v
              +----------------+
              |   test_gate    |
              |----------------|
              | ready_count    |
              | go             |
              | abort          |
              +----------------+
```

There is **one gate**, not two.

Each worker has its own pointer variable, but both pointer variables contain the same address.

This is similar to two people each having a piece of paper containing the same house address.

Their papers are separate.

The house is shared.

If Thread A atomically changes `ready_count`, Thread B and main are accessing that same counter.

This is possible because threads within a process share an address space.

### A lifetime requirement

`test_gate` is a local variable inside the iteration loop.

It exists for that iteration's scope.

We must not begin the next iteration and discard the current gate while a worker could still access it.

**That is one reason joining the workers correctly is essential.**

---

# PART II — ATOMIC OPERATIONS

## 8. Why Did We Need Atomic Variables?

Imagine an ordinary integer:

```
int ready_count = 0;
```

Two threads execute:

```
ready_count++;
```

It is tempting to assume the answer must be 2.

But incrementing a normal shared integer involves reading its value, adding 1, and writing the result.

A possible conceptual interleaving is:

```
Thread A                      Thread B
--------                      --------

Read ready_count = 0

                              Read ready_count = 0

Calculate 0 + 1

                              Calculate 0 + 1

Write 1

                              Write 1
```

Two workers incremented the counter, but its final value is only 1.

This is called a **lost update**.

In C, unsynchronized conflicting accesses to an ordinary shared variable constitute a data race, which is undefined behavior.

It is not merely that the counter sometimes produces an incorrect answer. The C language does not define the behavior of such a program.

We need synchronization.

We chose C11 atomics because the shared gate has a small number of synchronization variables and we already used atomics for Kestrel's builder reservation.

---

## 9. Understanding `atomic_fetch_add()`

The worker begins with:

```
int previous =
    atomic_fetch_add(&data->gate->ready_count, 1);
```

Let's break down the expression.

`data` points to the worker's context.

`data->gate` retrieves the pointer to the shared gate.

`data->gate->ready_count` accesses the gate's counter.

The `&` obtains the address of that atomic counter.

`atomic_fetch_add()` atomically adds 1 to it.

**The most important detail is that the function returns the value from BEFORE the addition.**

Example:

|Arrival|Previous value returned|Counter after increment|
|---|---|---|
|First worker|0|1|
|Second worker|1|2|

This is useful because each worker can determine its arrival order.

We don't need an additional variable recording which worker arrived first.

The atomic operation already gives us that information.

### Why not use `ready_count++`?

An increment on an ordinary shared `int` without synchronization is unsafe.

Incrementing an atomic integer using `++` is itself an atomic read-modify-write in C11, but `atomic_fetch_add()` explicitly returns the old value, which is exactly what our arrival-order logic needs.

---

## 10. Understanding `atomic_store()`

We use:

```
atomic_store(&data->gate->go, true);
```

This atomically writes `true` into the shared `go` flag.

It means the starting gate is now open.

We also use:

```
atomic_store(&data->gate->abort, true);
```

This tells workers to cancel.

For the main thread, both `data_a.gate` and `data_b.gate` refer to the same gate, so setting either pointer's `abort` field changes the same shared atomic object.

---

## 11. Understanding `atomic_load()`

We use:

```
atomic_load(&data->gate->go)
```

to atomically read the current state of `go`.

And:

```
atomic_load(&data->gate->abort)
```

to read the cancellation flag.

Every evaluation performs an atomic read.

This matters especially in our waiting loop: the worker must be able to observe changes made by another thread.

The atomic operations used in the test employ C11's default sequentially consistent memory ordering.

For this initial design, that avoids needing custom memory-order reasoning.

Sequential consistency provides a strong ordering model for the atomic operations, but it does not force the operating system to run threads simultaneously.

---

# PART III — THE WORKER FUNCTION

## 12. The Complete Worker Function

Here is the essential function we wrote:

```
void *worker_func(void *arg)
{
    worker_context *data = arg;

    int previous =
        atomic_fetch_add(&data->gate->ready_count, 1);

    if (previous == 1)
    {
        atomic_store(&data->gate->go, true);
    }
    else
    {
        while (
            atomic_load(&data->gate->go) == false &&
            atomic_load(&data->gate->abort) == false
        )
        {
        }
    }

    if (atomic_load(&data->gate->abort))
    {
        return NULL;
    }

    data->status =
        kestrel_topology_builder_create(&data->builder);

    return NULL;
}
```

Let's understand it from top to bottom.

---

## 13. Receiving the Worker Context

```
worker_context *data = arg;
```

`pthread_create()` starts a function with this signature:

```
void *worker_func(void *arg)
```

The pthread API accepts a generic `void *` argument because it cannot know what structure each application wants to pass to a worker.

In our case, we pass the address of a `worker_context`.

For example:

```
pthread_create(
    &thread_a,
    NULL,
    worker_func,
    &data_a
);
```

The fourth argument is `&data_a`.

The worker receives that address through `arg`.

We then assign it to a properly typed pointer:

```
worker_context *data = arg;
```

No structure is copied here.

The pointer refers to the original context created by main.

That is why assignments such as:

```
data->status = ...
```

modify the context that main will later inspect.

---

## 14. The Second Worker Opens the Gate

After announcing readiness:

```
int previous =
    atomic_fetch_add(&data->gate->ready_count, 1);
```

the worker checks:

```
if (previous == 1)
{
    atomic_store(&data->gate->go, true);
}
```

Why `previous == 1`?

Because `atomic_fetch_add()` returns the old value.

The first worker sees `previous == 0`.

The second worker sees `previous == 1`.

The second worker therefore knows that both workers have reached the gate.

**The second worker opens the gate, not the main thread.**

This was the design I originally proposed for Stage B.

It does not matter whether A or B arrives second.

The implementation responds to arrival order, not thread identity.

---

## 15. The Empty While Loop — How Does Waiting Actually Work?

This was one of the most confusing parts when implementing the test.

We wrote:

```
while (
    atomic_load(&data->gate->go) == false &&
    atomic_load(&data->gate->abort) == false
)
{
}
```

The loop body is empty.

At first, it looks as though the loop does nothing.

But **evaluating the condition is the work**.

A `while` loop checks its condition before each iteration.

As long as the condition remains true, it repeats.

Imagine:

```
go = false
abort = false
```

The loop asks:

```
Is go false?      YES
Is abort false?   YES

Continue waiting.
```

It checks again:

```
Is go false?      YES
Is abort false?   YES

Continue waiting.
```

Eventually the second worker executes:

```
atomic_store(&gate->go, true);
```

Now the waiting worker checks again:

```
Is go false?      NO

Stop waiting.
```

The loop ends.

Execution continues with the statements after it.

### This is called busy waiting

Other names include:

- Spinning
    
- Spin waiting
    
- Spin loop
    

The waiting thread remains active and repeatedly checks shared state.

It doesn't go to sleep.

That means it can consume CPU time while waiting.

This is acceptable for our small, controlled test, but not necessarily suitable for production code where waits might be long.

For longer waits, mutexes and condition variables are often preferable because they can block a thread without continuously polling.

### Why don't we increment the counter inside the loop?

Because `ready_count` counts **workers that have arrived**, not how many times a worker has checked the gate.

Each worker increments exactly once.

The waiting loop only observes `go` and `abort`.

---

## 16. Why Does the Worker Check `abort` Again?

After the waiting logic:

```
if (atomic_load(&data->gate->abort))
{
    return NULL;
}
```

This determines whether the worker should abandon the attempt.

There are two possible reasons a worker might exit the waiting loop:

1. The gate opened (`go == true`).
    
2. The experiment was cancelled (`abort == true`).
    

Leaving the loop alone does not tell us which event occurred.

So we check cancellation explicitly.

If cancellation is active, the worker returns without attempting builder creation.

If cancellation isn't active, it continues to:

```
data->status =
    kestrel_topology_builder_create(&data->builder);
```

### What does `return NULL` mean here?

The worker function returns `void *`, so `return NULL` means the worker returns a null pointer as its thread-function return value.

It does **not** mean the topology builder was destroyed.

It does **not** mean the builder-creation status is `NULL`.

The worker's builder and status results are stored in its context.

Main ignores the thread function's return pointer by calling:

```
pthread_join(thread_a, NULL);
```

We intentionally communicate builder results through the worker contexts instead.

---

# PART IV — THE MAIN THREAD

## 17. Why Is There a Loop of 1,000 Iterations?

At the beginning of `main()`:

```
for (int i = 0; i < 1000; i++)
{
    ...
}
```

Each iteration performs an entire coordinated concurrency experiment.

One iteration means:

```
Initialize gate
      ↓
Initialize worker contexts
      ↓
Create two threads
      ↓
Workers reach starting gate
      ↓
Second worker opens gate
      ↓
Workers attempt builder creation
      ↓
Join both workers
      ↓
Verify results
      ↓
Destroy builders
      ↓
Test reservation recovery
      ↓
Proceed to next iteration
```

A thousand iterations do not mean a thousand threads running simultaneously.

We create **two worker threads per iteration**.

We join them before the next iteration.

Across a successful full run, this represents 2,000 worker-thread creation attempts, plus the main thread coordinating them.

The objective is to repeat the experiment under many scheduling opportunities.

---

## 18. Initializing a Fresh Gate

At the beginning of each iteration:

```
start_gate test_gate;

atomic_init(&test_gate.ready_count, 0);
atomic_init(&test_gate.go, false);
atomic_init(&test_gate.abort, false);
```

This creates a new gate for the current iteration.

We initialize it to:

```
ready_count = 0
go          = false
abort       = false
```

This is important because a previous iteration would have ended with `go == true` and `ready_count == 2`.

Reusing that state would defeat the purpose of the starting gate.

Every experiment must start from the same initial conditions.

Also, all atomic initialization must happen before we start any worker that might access the gate.

---

## 19. Creating and Connecting the Worker Contexts

```
worker_context data_a = {0};
worker_context data_b = {0};

data_a.gate = &test_gate;
data_b.gate = &test_gate;
```

The `{0}` initializer gives the context fields their zero-initialized state.

Both builder pointers initially become `NULL`.

The gate pointers are then assigned the address of the shared gate.

This gives us:

```
Thread A → data_a → test_gate
Thread B → data_b → test_gate
Main     → test_gate
```

The worker contexts are private to their respective result-producing workers.

The gate is shared.

---

## 20. Creating the Threads

```
int result_a =
    pthread_create(&thread_a, NULL, worker_func, &data_a);

int result_b =
    pthread_create(&thread_b, NULL, worker_func, &data_b);
```

Let's recall the parameters.

```
pthread_create(
    &thread_a,    // Where pthread stores the thread identifier
    NULL,         // Default thread attributes
    worker_func,  // Function the new thread executes
    &data_a       // Argument passed to that function
);
```

When successful, `pthread_create()` returns 0.

When it fails, it returns a nonzero error number.

A successfully created worker may start executing immediately.

That is why our worker function must wait at the gate instead of immediately calling builder creation.

The gate makes the experiment independent of whether A or B begins executing first.

---

## 21. Why Cancellation Must Happen Before Joining

We check the creation results:

```
if (result_a != 0)
{
    atomic_store(&data_a.gate->abort, true);
}

if (result_b != 0)
{
    atomic_store(&data_b.gate->abort, true);
}
```

Both pointers refer to the same gate, so either store sets the shared cancellation flag.

### The deadlock we nearly introduced

Imagine:

```
Main creates Thread A successfully.

Thread A:
    ready_count = 1
    waits for second worker

Main attempts Thread B creation.

Thread B creation FAILS.
```

If main immediately executes:

```
pthread_join(thread_a, NULL);
```

before setting `abort`, it waits for A to finish.

But A is waiting for the gate to open.

The gate cannot open because the second worker does not exist.

We get:

```
Main waits for A to finish.

A waits for a second worker.

Second worker does not exist.
```

Neither can make progress.

This is a **deadlock**.

The fix is to set `abort = true` immediately after detecting a thread-creation failure and **before joining any waiting worker**.

The surviving worker can then observe the cancellation, return, and be joined.

This is a general concurrency principle:

> Never wait for a thread to finish while it is blocked waiting for an action that you still need to perform.

---

## 22. Understanding `pthread_join()`

The code initializes:

```
int join_a = -1;
int join_b = -1;
```

Then:

```
if (result_a == 0)
{
    join_a = pthread_join(thread_a, NULL);
}

if (result_b == 0)
{
    join_b = pthread_join(thread_b, NULL);
}
```

`pthread_join()` waits until the specified thread has terminated.

A successful join returns 0.

We only attempt to join threads whose creation succeeded.

The initial value `-1` represents the fact that no successful join has yet occurred.

If thread creation failed, its corresponding join variable remains `-1`.

This lets the test use:

```
if (join_a != 0 || join_b != 0)
```

to detect that the full two-worker experiment did not complete successfully.

### Why joining matters beyond waiting

Joining also provides the synchronization needed for main to safely observe the writes performed by a completed worker.

For example, a worker executes:

```
data->status =
    kestrel_topology_builder_create(&data->builder);
```

After main successfully joins that worker, it can inspect the worker's `status` and `builder` fields.

Without establishing that the worker has finished, those fields might still be changing.

**Joining is both a lifecycle operation and an important synchronization boundary.**

---

# PART V — ASSERTIONS AND FAILURE HANDLING

## 23. Understanding the `CHECK` Macro

The test uses a macro named `CHECK`.

Its basic structure is:

```
#define CHECK(cond, msg)               \
    do                                 \
    {                                  \
        total++;                       \
        if (!(cond))                   \
        {                              \
            fails++;                   \
            printf("FAIL: %s\n", msg); \
        }                              \
        else                           \
        {                              \
            printf("PASS: %s\n", msg); \
        }                              \
    } while (0)
```

A macro is processed by the C preprocessor.

Each use of `CHECK` expands into the statements defined by the macro.

It accepts:

- `cond`: The condition to test.
    
- `msg`: The message to print.
    

For example:

```
CHECK(10 > 5, "Ten is greater than five");
```

This increments `total`, evaluates the condition, and prints PASS if the condition is true.

If the condition is false, it increments `fails` and prints FAIL.

### The counters

```
static int fails = 0, total = 0;
```

`total` counts how many assertions have been evaluated.

`fails` counts how many assertions have failed.

The counters are maintained by main, not by the worker threads, so they do not need to be atomic in this program.

The `static` keyword here gives these file-scope variables internal linkage. It does not make them thread-local.

### Why `do { ... } while (0)`?

This is a common C macro technique.

It makes a multi-statement macro behave syntactically like a single statement.

The condition `while (0)` is false, so the body runs only once.

It is not an actual repeated testing loop.

**Important:** The `CHECK` macro only records a result. It does not stop the program or clean up resources.

That is why we still need ordinary `if` conditions and `break` statements.

---

## 24. The First Checkpoint — Is It Safe to Inspect Results?

After joining:

```
CHECK(join_a == 0 && join_b == 0,
      "Thread joining returns 0 on success");
```

Then:

```
if (join_a != 0 || join_b != 0)
{
    // Report failure
    // Clean up successfully joined workers
    // Stop the test
}
```

Why do we need both the assertion and the `if`?

Because they serve different purposes.

`**CHECK**` records whether the expected condition passed.

`**if**` controls what the program is allowed to do next.

If a worker failed to start, its `status` is not a genuine result from `builder_create()`.

If a worker started but joining failed, it might still be running.

We must not blindly inspect such a worker's context.

### Cleanup in a failure path

If A joined successfully but B did not, it is safe to inspect and destroy A's builder.

It is not necessarily safe to inspect B's builder.

This is why the failure branch checks join results separately before accessing worker contexts.

For a join failure where worker completion cannot be confirmed, the standalone test must terminate rather than start another iteration.

---

## 25. Checking That Both Workers Reached the Gate

The test includes:

```
CHECK(
    atomic_load(&test_gate.ready_count) == 2,
    "Both workers reached the starting gate"
);
```

This verifies the readiness counter reached 2.

It is a Stage B-specific check.

Ideally, it belongs after establishing that both workers joined successfully, so it represents a completed two-worker experiment.

A value of 2 tells us both workers announced readiness.

It does not, by itself, prove that both were executing the builder-creation instruction simultaneously.

---

## 26. Counting Successful Builder Creations

The code uses:

```
uint8_t check = 0;
uint8_t test_builder = 0;
```

These are two local variables serving different purposes.

### `check`

Counts how many worker results report successful builder creation.

```
if (data_a.status == KESTREL_STATUS_SUCCESS)
{
    check += 1;
    test_builder = 1;
}

if (data_b.status == KESTREL_STATUS_SUCCESS)
{
    check += 1;
    test_builder = 2;
}
```

Possible results:

|`check`|Meaning|
|---|---|
|0|Neither worker reported success|
|1|Exactly one worker reported success|
|2|Both workers reported success|

Only `check == 1` is acceptable.

```
CHECK(check == 1,
      "Builder create asserts only one active builder");
```

### `test_builder`

Records which worker succeeded.

- `1` means Thread A.
    
- `2` means Thread B.
    

Why do we need it?

Because the next assertions must check the correct winner and loser.

For example, if A succeeded, we expect:

```
A.builder != NULL
A.status  == SUCCESS

B.builder == NULL
B.status  == INVALID_STATE
```

If B succeeded, the expectations are reversed.

### Don't confuse `check` and `CHECK`

C is case-sensitive.

`check` is the local success counter.

`CHECK` is the macro used to evaluate assertions.

They are unrelated identifiers.

---

## 27. Why We Verify Before Destroying the Builder

The test verifies:

```
CHECK(data_a.builder != NULL,
      "Successful thread should have a LIVE builder");
```

or the equivalent assertion for B.

These checks must happen before destruction.

Why?

Because our destroy function makes the pointer `NULL`.

If we destroyed the builder before checking whether the winner had a live pointer, the assertion would fail for the wrong reason.

The correct order is:

```
Workers finish
      ↓
Inspect status values
      ↓
Identify winner and loser
      ↓
Check builder pointers
      ↓
Destroy live builder
```

This is a testing principle:

> Verify the state you intend to test before performing an operation that changes that state.

---

## 28. Cleanup and Builder Ownership

After verification:

```
if (data_a.builder != NULL)
{
    kestrel_topology_builder_destroy(&data_a.builder);

    CHECK(data_a.builder == NULL,
          "LIVE builder becomes NULL after destruction");
}
```

The same logic is applied to B.

Only the successful worker should have a non-NULL builder.

Therefore, the test normally destroys one builder.

It checks each pointer independently so unexpected non-NULL pointers can also be cleaned up after both workers have finished.

The important ownership rule is:

**The worker creates the builder, but main is responsible for destroying it after verification.**

Workers do not destroy their own builder before returning.

That is deliberate.

If the winning worker immediately destroyed its builder, the other worker might later acquire the newly released reservation, allowing two sequential successful creations and invalidating the intended single-live-builder experiment.

Holding the winning builder alive until both workers have completed ensures that the reservation remains held during the entire experiment.

---

## 29. Testing Reservation Recovery

After cleanup:

```
kestrel_topology_builder_t *builder_test = NULL;

CHECK(
    kestrel_topology_builder_create(&builder_test)
        == KESTREL_STATUS_SUCCESS,
    "Builder creation succeeds after reservation release"
);

kestrel_topology_builder_destroy(&builder_test);

CHECK(builder_test == NULL,
      "Recovery builder pointer becomes NULL");
```

Why create another builder?

Because the test must verify more than the ability to reject a competing worker.

We must also verify that the reservation is released when the winning builder is destroyed.

Otherwise, the builder might become impossible to create again.

The recovery attempt verifies:

```
Reservation available
      ↓
Worker A claims reservation
      ↓
Worker B is rejected
      ↓
Main destroys A's builder
      ↓
Reservation becomes available again
      ↓
Main successfully creates another builder
      ↓
Main destroys recovery builder
```

This confirms the expected lifecycle can repeat.

---

## 30. The Second Checkpoint — Should Another Iteration Begin?

At the end:

```
if (fails > 0)
{
    printf("Concurrency iteration test stopped\n");
    printf("REPORT: Iteration %d failed", i + 1);
    break;
}
```

This is the second major checkpoint.

By this point, the normal experiment has completed and its resources have been cleaned up.

If any assertion failed, the program stops the stress-test loop.

Why `fails > 0` rather than `fails > 1`?

Because **one failed assertion is enough to fail the test**.

Why don't we reset `fails` every iteration?

Because this test stops at its first failed iteration.

As long as `fails == 0`, all previous completed iterations passed.

If a failure happens, `fails` becomes positive, and the loop stops.

The final code:

```
if (fails == 0)
{
    return 0;
}

return 1;
```

returns:

- `0`: Test process succeeded.
    
- `1`: Test process failed.
    

This is useful because Make, shell scripts, and continuous-integration systems can examine the program's exit status.

Printing `"FAIL"` or `"FAILURE"` alone does not make the executable return a failure status.

---

# PART VI — PUTTING THE ENTIRE EXECUTION TOGETHER

## 31. A Complete Successful Iteration

Here is one possible execution schedule.

```
MAIN                    THREAD A                  THREAD B
----                    --------                  --------

Initialize gate

ready_count = 0
go = false
abort = false

Initialize data_a
Initialize data_b

Both point to gate

Create A --------------> Starts

                        fetch_add returns 0
                        ready_count becomes 1

                        previous != 1

                        Enters waiting loop

Create B ------------------------------------------> Starts

                                                   fetch_add returns 1
                                                   ready_count becomes 2

                                                   previous == 1

                                                   Sets go = true

                        Observes go = true

                        Exits waiting loop

                        Checks abort               Checks abort

                        Calls builder_create()     Calls builder_create()

                        SUCCESS                    INVALID_STATE

                        Stores result              Stores result

                        Returns                    Returns

Join A
Join B

Check ready_count == 2

Count successes:
    check = 1

Identify winner:
    test_builder = 1

Verify:
    A.builder != NULL
    B.builder == NULL
    B.status == INVALID_STATE

Destroy A.builder

Verify A.builder == NULL

Create recovery builder

Verify success

Destroy recovery builder

Check fails == 0

Proceed to next iteration
```

The sequence is illustrative.

The operating system may schedule the two workers differently.

Thread B might succeed and A might lose.

Either outcome is valid.

The desired result is that exactly one worker acquires the process-wide reservation.

---

## 32. A Complete Cancellation Scenario

Suppose Thread B fails to start.

```
MAIN                           THREAD A
----                           --------

Initialize gate

Create Thread A -------------> Starts

                               ready_count = 1

                               Waits for go or abort

Attempt Thread B creation

Thread B creation FAILS

Set abort = true

                               Observes abort == true

                               Exits waiting loop

                               Returns NULL

Join Thread A

Record failed thread creation

Skip normal winner/loser test

Stop stress test
```

Without cancellation, A could remain stuck waiting for a second worker that will never arrive.

This is why `abort` exists.

### Important cancellation distinction

A cancelled worker did not necessarily execute builder creation.

Its context's default status value must not be interpreted as a genuine `builder_create()` result.

The test first establishes whether the worker lifecycle completed successfully before performing the normal result verification.

---

# PART VII — WHY THE TEST MATTERS

## 33. Why Exactly 10 Assertions Per Successful Iteration?

One normal Stage B iteration evaluates:

|#|Assertion|
|---|---|
|1|Both threads were created|
|2|Both threads were joined|
|3|Both workers reached the starting gate|
|4|Exactly one builder creation succeeded|
|5|Losing worker's builder pointer is NULL|
|6|Losing worker returned `INVALID_STATE`|
|7|Winning worker's builder pointer is non-NULL|
|8|Winning builder pointer becomes NULL after destruction|
|9|Builder creation succeeds after reservation release|
|10|Recovery builder pointer becomes NULL after destruction|

Therefore:

```
10 assertions per iteration
× 1,000 iterations
-------------------------
10,000 assertions
```

The successful final output was:

```
Total: 10000, Fails: 0
```

This means all 10,000 assertions executed and none reported a failure.

It does not mean that 10,000 threads executed simultaneously.

It means 1,000 experiments, each involving two worker threads, completed successfully.

---

## 34. What Did Sanitizer Testing Add?

Ordinary test assertions verify the specific behavior that we explicitly check.

But they cannot automatically detect every kind of memory or threading problem.

We therefore used compiler sanitizers.

### AddressSanitizer (ASan)

Compiler flag:

```
-fsanitize=address
```

Helps detect memory errors such as:

- Use-after-free.
    
- Out-of-bounds memory accesses.
    
- Certain memory lifetime violations.
    

### UndefinedBehaviorSanitizer (UBSan)

Compiler flag:

```
-fsanitize=undefined
```

Helps detect certain kinds of undefined behavior, such as signed integer overflow and invalid operations covered by its instrumentation.

### ThreadSanitizer (TSan)

Compiler flag:

```
-fsanitize=thread
```

Helps detect data races between threads.

For example, accidentally replacing properly atomic shared-state accesses with unsynchronized ordinary accesses could introduce a race that TSan may report.

ASan and UBSan can be used together.

TSan requires a separate compatible build from ASan.

### The validation result

The coordinated concurrency test completed 1,000 iterations with 10,000 passing assertions under both the reported ASan/UBSan and TSan configurations.

No sanitizer diagnostics were reported in those successful runs.

### Does that prove the implementation has no bugs?

No.

A stress test can only exercise the execution schedules and inputs that actually occur during its runs.

Sanitizers detect many important classes of bugs, but they are not mathematical proofs of correctness.

In particular, atomics can prevent data races while a higher-level synchronization protocol still has a logical bug.

The strongest conclusion is:

> Kestrel's single-active-builder lifecycle passed the implemented coordinated-start stress test over 1,000 iterations, with zero failed assertions and no reported sanitizer errors in those runs.

That is meaningful engineering evidence, but it does not eliminate the need for reasoning about the actual atomic protocol.

---

# PART VIII — COMMON CONFUSIONS AND LESSONS

## 35. Questions I Had While Building This

### Isn't `pthread_create()` enough to make both workers compete simultaneously?

No.

`pthread_create()` creates a thread, but the operating system controls when it runs.

One worker may finish its builder-creation call before the other starts.

The starting gate helps coordinate readiness before either worker is permitted to proceed.

### Why do both workers need the same gate?

Because they must coordinate through shared state.

Separate gates would have separate counters and flags, so each worker would be waiting on its own independent synchronization object.

### Why does `atomic_fetch_add()` return 0 for the first worker?

Because it returns the counter's previous value.

The counter changes from 0 to 1, but the return value is 0.

The second arrival changes it from 1 to 2 and receives 1.

### Why is the loop body empty?

Because the worker is waiting by repeatedly evaluating the atomic condition.

It exits when another thread changes `go` or `abort`.

### Why can't we just use ordinary Boolean variables?

Because multiple threads would be reading and writing them without synchronization.

C11 atomic operations allow us to communicate through those shared fields without introducing data races on them.

### Why not use a mutex?

A mutex could also protect shared gate state.

For this controlled experiment, C11 atomics allow a small synchronization design without introducing mutexes and condition variables.

The trade-off is that the waiting loop continuously consumes CPU while it spins.

### Why can't main join immediately after creating A?

Because A might be waiting for B to arrive or for cancellation.

If B failed to start, main must set `abort` before joining A.

Otherwise, both might wait forever.

### Why must both worker contexts remain alive?

Because the worker functions access their contexts through pointers.

If the objects ceased to exist while workers were using them, those pointers would become invalid.

We keep the context objects alive until the workers are confirmed finished.

### Why do we use `CHECK` and `if` separately?

`CHECK` records a test result.

`if` controls execution.

A failed assertion doesn't automatically prevent unsafe operations from happening afterward.

### Why doesn't the worker destroy its builder?

Because we need the winning builder to remain alive while the other worker attempts creation.

Main destroys it after both workers have finished and the test has verified the winner/loser results.

### What is the difference between a data race and a race condition?

A **data race** is a specific problem involving unsynchronized conflicting accesses to memory, at least one of which is a write. In C, this causes undefined behavior.

A **race condition** is broader: a program's result may depend on the timing or ordering of concurrent operations.

Not every race condition is a C data race.

For example, which worker wins the atomic builder reservation depends on scheduling, but that is intentional and safe under the intended atomic design.

---

## 36. Important Limitations of This Exact Test

There are a few things worth remembering when reviewing the implementation months later.

**First:** Coordinated arrival is not simultaneous execution. The second worker may open the gate and attempt builder creation before the first worker is scheduled again. The test deliberately improves contention timing but cannot guarantee overlap at the atomic instruction.

**Second:** The busy-wait loop has no timeout. If the gate protocol were broken, the test could hang. The cancellation logic handles thread-creation failures but is not a general-purpose watchdog for every possible malfunction.

**Third:** The test's normal path assumes that both workers can be joined successfully before their contexts are inspected. A failed join must be treated as a fatal test-harness condition, because the worker might still be running.

**Fourth:** The test verifies the lifecycle across many executions. It does not prove that unrelated future operations on a live topology builder are thread-safe. Protecting builder creation is different from protecting arbitrary concurrent mutation of builder contents.

**Fifth:** The counter and gate flags being atomic does not automatically make the entire algorithm correct. Correct operation still depends on initialization, arrival order, cancellation, thread lifetime, and cleanup being properly coordinated.

These limitations do not invalidate the test. They define what the test actually establishes.

---

# PART IX — THE SIX-MONTH MEMORY REFRESHER

## 37. Remember the Test in 60 Seconds

I built this test because Kestrel must allow only one active topology builder per process.

I created two pthreads that attempt to create a builder.

To improve contention, I introduced a single shared gate containing three atomic variables:

```
ready_count
go
abort
```

Both worker contexts point to that same gate.

Each worker atomically increments `ready_count` once.

The first arrival sees the old value 0 and spins until `go` or `abort` changes.

The second arrival sees the old value 1 and opens the gate by setting `go = true`.

Both workers then attempt builder creation.

Kestrel's own process-wide atomic reservation decides which succeeds.

Main joins both workers, verifies exactly one success, checks the loser status and pointer, destroys the winning builder, and verifies that the reservation can be reacquired.

The process repeats 1,000 times.

Each successful iteration performs 10 assertions.

The final test passed:

```
Total: 10000, Fails: 0
```

ASan/UBSan and TSan validation runs also reported zero failed assertions and no sanitizer errors.

---

## 38. The Five Concepts I Must Remember

**1. Threads share process memory, but not every local variable is shared.**

`data_a` and `data_b` are separate objects. Both point to the same `test_gate`.

**2. Atomic operations protect shared synchronization state.**

`atomic_fetch_add()`, `atomic_store()`, and `atomic_load()` allow coordinated access to the gate's fields without ordinary data races.

**3. An empty** `**while**` **loop can be an active waiting mechanism.**

The condition is repeatedly evaluated until another thread changes the atomic flag.

**4. Thread joins are synchronization boundaries.**

Main must wait for workers to finish before safely inspecting their result contexts.

**5. Testing concurrency means reasoning about timing and ownership.**

It's not sufficient to launch multiple threads and hope a dangerous scheduling situation occurs. Deliberately coordinating their starting conditions provides stronger test coverage.

---

## 39. Mental Reconstruction Exercise

If I return to this note in six months, I should be able to answer:

1. Why does `atomic_fetch_add()` return 0 to the first worker?
    
2. Why do both contexts store the same gate pointer?
    
3. What makes the first worker leave its empty `while` loop?
    
4. Why does the second arriving worker open the gate?
    
5. Why must main set `abort` before joining workers after a thread-creation failure?
    
6. Why do we join workers before reading their status fields?
    
7. Why must the winning builder remain alive until both workers have completed their attempts?
    
8. Why do we attempt to create a recovery builder after cleanup?
    
9. Why does `fails > 0` stop the stress test?
    
10. What can Stage B establish that Stage A could not deliberately exercise, and what does Stage B still not guarantee?
    

If I can explain those answers without referring to the code, I understand the design.

---

## Final Takeaway

This test is not fundamentally about making two threads run at exactly the same instant.

It is about **coordinating two independent execution flows, safely communicating through shared atomic state, and verifying that a process-wide ownership invariant remains intact**.

The implementation combines several essential systems-programming ideas:

- Thread creation and joining.
    
- Pointer-based communication.
    
- Shared versus independent state.
    
- Atomic read-modify-write operations.
    
- Busy waiting.
    
- Cancellation and deadlock avoidance.
    
- Resource ownership.
    
- Cleanup and lifecycle recovery.
    
- Repeated concurrency validation.
    
- Sanitizer-assisted testing.
    

These principles will remain useful long after WP-02 is complete.

**Kestrel — KES-004 / WP-02.4: Coordinated-Start Concurrency Validation**

**Result: 1,000 iterations. 10,000 checks. Zero failures.**

_One man regiment. 🦅_