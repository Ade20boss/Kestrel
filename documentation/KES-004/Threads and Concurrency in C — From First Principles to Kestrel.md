

**Project:** Kestrel  
**Subsystem:** KES-004 — Topology  
**Work Package:** WP-02.3 — Concurrent Builder Creation  
**Language:** C11 + POSIX Threads (`pthread`)

Tags: #C #SystemsProgramming #Concurrency #Pthreads #Kestrel #LearningNotes

---

## 1. Why am I learning threads?

In Kestrel, I implemented a process-wide restriction:

> Only one topology builder is allowed to be active in the process at any given time.

This restriction is enforced using a shared atomic Boolean:

```
static atomic_bool is_builder_active = false;
```

When a thread tries to create a builder, the creation function attempts to change this variable from `false` to `true` atomically.

If the change succeeds, the thread has acquired the reservation and can proceed with creating the builder.

If the variable is already `true`, the creation attempt fails with `KESTREL_STATUS_INVALID_STATE`.

I have already tested this behaviour when builder creation happens sequentially.

But what if **two threads attempt to create a builder at nearly the same time?**

I need to verify that both cannot successfully acquire the reservation.

That's why I'm learning multithreading.

**Important:** I am not making the topology builder generally thread-safe. I am writing a multithreaded test to verify one specific concurrency guarantee.

---

## 2. What is a thread?

A **process** is a running instance of a program.

When I execute a compiled Kestrel test, the operating system runs it as a process.

A **thread** is a sequence of instructions being executed within a process.

When a C program starts, it already has a thread executing `main()`. This is commonly called the **main thread**.

A process can contain additional threads.

For example:

```
                 KESTREL PROCESS
                       |
          +------------+------------+
          |            |            |
      Main Thread   Thread A     Thread B
          |            |            |
       main()       worker()     worker()
```

The three threads belong to the same process, but they can execute different instructions independently.

The operating system schedules their execution.

They might:

- Execute on different CPU cores at the same time.
    
- Take turns executing on the same CPU core.
    
- Be interrupted or delayed at different moments.
    

**Concurrency does not automatically mean simultaneous execution.**

It means there are multiple sequences of execution whose progress can overlap.

### Threads versus ordinary function calls

Consider:

```
void greet(void)
{
    printf("Hello\n");
}
```

If I call `greet()` normally from `main()`, the main thread executes that function.

```
Main Thread
    |
    | Executes main()
    |
    | Calls greet()
    |
    | Executes greet()
    |
    | Returns to main()
    |
    | Continues main()
```

There is still only one thread executing those instructions.

Calling another function does not create another thread.

But if I create a new thread and tell it to execute `greet()`, that function runs on the new thread instead.

The main thread can continue executing its own instructions.

**This is the fundamental difference: a function call uses the current thread; thread creation introduces another sequence of execution.**

---

## 3. What memory do threads share?

Threads belonging to the same process share an address space.

This means they can access the same global variables, allocated heap objects, and other memory objects when they have access to their addresses.

However, each thread has its own stack and execution state.

### Shared memory

In Kestrel:

```
static atomic_bool is_builder_active = false;
```

This variable exists once within the process.

Thread A and Thread B do not get independent copies of it.

Both access the same variable.

```
            SAME PROCESS

       SHARED GLOBAL MEMORY

        is_builder_active
              |
       +------+------+
       |             |
    Thread A       Thread B
```

This is why the atomic operation matters.

Both threads can attempt to modify the same shared variable.

### Separate stacks

Each thread has its own stack, which holds things such as its local function variables and function-call information.

But an important distinction is:

**Having separate stacks does not mean threads are forbidden from accessing each other's stack memory.**

Threads share an address space.

If Thread A has a valid pointer to an object on the main thread's stack, Thread A can access that object while it remains alive, provided the accesses are properly coordinated.

This is important because our Kestrel worker contexts will be created in `main()` and accessed by the worker threads.

### What does `static` mean here?

For this declaration:

```
static atomic_bool is_builder_active = false;
```

The file-scope `static` gives the variable **internal linkage**.

That means other `.c` files cannot directly refer to this variable by name.

It does NOT mean each thread has its own copy.

All threads still share the same atomic variable.

---

## 4. What is a worker function?

A **worker function is simply an ordinary C function that a newly created thread is told to execute.**

It is not a special C keyword.

It is not a new category of function.

It is just a function containing instructions we want another thread to execute.

For example:

```
void print_hello(void)
{
    printf("Hello\n");
}
```

This is an ordinary C function.

If I arrange for another thread to execute it, I could call it that thread's worker function.

### Why do we need a worker function?

Imagine creating a new thread.

The obvious question is:

**What instructions is this new thread supposed to execute?**

Should it print something? Perform a calculation? Allocate memory? Create a Kestrel builder?

It needs to be told what to do.

So when we create a thread, we give the threading library a function that the thread should begin executing.

That function is often called the worker function.

The phrase **thread entry point** simply means the function where the newly created thread starts running our code.

For Kestrel, our worker's job will be:

1. Receive information identifying its builder pointer and where to record its result.
    
2. Call `kestrel_topology_builder_create()`.
    
3. Save the returned status.
    
4. Finish.
    

Both Thread A and Thread B can execute the **same worker function**.

They don't need separate function definitions.

They only need different data.

---

## 5. How can two threads execute the same function with different data?

Consider an ordinary C function:

```
void print_number(int number)
{
    printf("%d\n", number);
}
```

Calling it twice:

```
print_number(10);
print_number(20);
```

executes the same instructions with different arguments.

The first call receives `10`; the second receives `20`.

We want something similar with threads.

Thread A should work with builder A.

Thread B should work with builder B.

Both should execute the same function, but receive different information.

For this, we need to pass an argument to each worker.

---

## 6. Why do we need a worker context?

Each Kestrel worker must remember two things:

- The builder pointer it is trying to create.
    
- The status returned by the creation function.
    

These pieces of data belong together.

We can group them inside a C struct.

We call this a **worker context**.

The word _context_ is just a descriptive name for the information a worker needs to perform its task.

There's nothing special about it in C.

Conceptually:

```
Worker Context A
+----------------------------+
| builder pointer: NULL      |
| creation status: pending   |
+----------------------------+

Worker Context B
+----------------------------+
| builder pointer: NULL      |
| creation status: pending   |
+----------------------------+
```

The two contexts are separate objects.

When a worker finishes, it writes its result into its own context.

The main thread can later examine both contexts to determine what happened.

### Why pass the context by address?

Suppose `main()` creates a context and then gives its address to a worker.

The worker can access the actual context created by `main()`.

If it changes a field in that context, `main()` can later see the change.

We are not automatically copying the entire struct.

We are passing a pointer to the original object.

This is the same pointer concept used throughout Kestrel.

---

## 7. Understanding `void *arg`

This was initially one of the most confusing parts.

Let's start with pointers.

An `int *` points to an integer.

A `struct WorkerData *` points to a `struct WorkerData`.

But:

```
void *arg;
```

means `arg` is an object pointer whose declaration does not specify the type of object it points to.

A `void *` can hold the address of different object types.

### Why does POSIX use `void *`?

The POSIX threading library is general-purpose.

It doesn't know whether my worker needs an integer, a struct, or some other object.

Rather than requiring a different thread-creation function for every data type, POSIX lets us supply an object address using `void *`.

**The threading library doesn't know the type of my application data, but my worker function does.**

### How does the worker recover the type?

Imagine this struct:

```
struct WorkerData
{
    int number;
};
```

Suppose I pass the address of a `struct WorkerData` object to a worker.

Inside the worker, I can write:

```
struct WorkerData *data = arg;
```

This means:

> The address received through `arg` points to a `struct WorkerData`, so I am storing it in a pointer of that type.

Then I can access:

```
data->number
```

The `->` operator accesses a member of a struct through a pointer.

### Important rules

- A `void *` stores an address, not the object itself.
    
- A `void *` cannot be directly dereferenced in standard C.
    
- We must use an appropriately typed pointer to access the object.
    
- The type we assume must match the actual object passed.
    
- The object must remain alive while the worker accesses it.
    

For our Kestrel test, `arg` will contain the address of the relevant worker context.

---

## 8. Understanding `pthread_create()`

POSIX provides `pthread_create()` to create a new thread.

We include:

```
#include <pthread.h>
```

Its function declaration is:

```
int pthread_create(
    pthread_t *thread,
    const pthread_attr_t *attr,
    void *(*start_routine)(void *),
    void *arg
);
```

The syntax looks intimidating, but the idea is straightforward:

> Create a new thread, tell it which function to run, give that function an argument, and store a way to identify the thread.

Let's examine the four arguments.

### First argument: `pthread_t *thread`

`pthread_t` is the POSIX type used to identify a thread.

For example:

```
pthread_t thread_a;
```

When we pass `&thread_a` to `pthread_create()`, we're giving it the address of the variable where it can store the new thread's identifier.

This is similar to other C functions that receive pointers to write results into caller-owned variables.

### Second argument: `const pthread_attr_t *attr`

This specifies optional settings used when creating the thread.

If we pass `NULL`, POSIX uses default thread attributes.

For our current Kestrel test, we can use the defaults.

We don't need to study thread attributes yet.

### Third argument: `start_routine`

This tells the library which function the new thread should run.

For example, if our function is named `worker`, we pass:

```
worker
```

We do NOT call it ourselves.

There is an important difference between:

```
worker(arg);
```

and passing:

```
worker
```

The first invokes the function on the current thread.

The second supplies the function to `pthread_create()` so that the new thread can invoke it.

### Fourth argument: `void *arg`

This is the address we want the worker function to receive.

For example:

```
pthread_create(&thread_a, NULL, worker, &data_a);
```

means:

1. Create a new thread.
    
2. Store its identifier in `thread_a`.
    
3. Use default thread attributes.
    
4. Begin executing `worker`.
    
5. Give `worker` the address of `data_a`.
    

The new thread receives `&data_a` through its function parameter named `arg`.

### What does `pthread_create()` return?

It returns an integer status code.

- `0`: the thread was successfully created.
    
- Nonzero: an error occurred.
    

This return value is **not the result produced by the worker function**.

It only tells us whether the thread-creation operation succeeded.

A successful `pthread_create()` does not mean the worker's job succeeded.

Those are separate things.

---

## 9. Why does the worker function use this strange syntax?

A POSIX worker function has the shape:

```
void *worker(void *arg)
```

This means:

- The function receives one argument of type `void *`.
    
- The function returns a `void *`.
    

The input pointer lets us give the worker data.

The return pointer lets the worker optionally provide a result when it finishes.

If no return value is needed, the function can return `NULL`.

For our Kestrel test, we intend to store the creation status directly in each worker's context.

### What about this syntax?

```
void *(*start_routine)(void *)
```

This describes a pointer to a function.

Read it in pieces:

- `start_routine`: the parameter name.
    
- `(*start_routine)`: it's a pointer to a function.
    
- `(void *)`: the function accepts one `void *`.
    
- `void *` at the beginning: the function returns a `void *`.
    

This syntax tells the compiler what kind of function `pthread_create()` expects.

Our worker must have a compatible function signature.

---

## 10. What exactly happens when we create two threads?

Imagine `main()` has already prepared two worker contexts.

It then calls:

```
pthread_create(&thread_a, NULL, worker, &data_a);
pthread_create(&thread_b, NULL, worker, &data_b);
```

Assume both calls succeed.

What happens?

```
                    MAIN THREAD
                         |
                Creates data_a
                Creates data_b
                         |
                Creates Thread A
                Creates Thread B
                         |
               +---------+---------+
               |                   |
               v                   v
           THREAD A             THREAD B
               |                   |
         Starts worker()      Starts worker()
               |                   |
        arg = &data_a         arg = &data_b
               |                   |
        Uses context A        Uses context B
               |                   |
        Calls Kestrel         Calls Kestrel
        builder_create()      builder_create()
               |                   |
               +---------+---------+
                         |
                         v
                 SHARED ATOMIC
                is_builder_active
```

The two threads execute the same function, but each receives a different context address.

Each worker can therefore write its results into its own struct.

And both workers attempt to acquire the same Kestrel atomic reservation.

---

## 11. What is `pthread_join()`?

Here's an important problem.

`pthread_create()` starts a new thread, but **does not wait for that thread to finish**.

After creating Thread A, `main()` can continue executing.

Thread A might still be running.

The same applies to Thread B.

But we need both workers to finish before we examine their results.

For this, POSIX provides:

```
pthread_join()
```

Its declaration is:

```
int pthread_join(
    pthread_t thread,
    void **retval
);
```

### First argument: `thread`

Identifies the thread we want to wait for.

### Second argument: `retval`

Optionally receives the pointer returned by the worker function.

If we don't need the worker's return value, we can pass `NULL`.

### Example

```
pthread_join(thread_a, NULL);
pthread_join(thread_b, NULL);
```

Assuming both calls succeed:

- The first call waits until Thread A finishes, unless it has already finished.
    
- The second waits until Thread B finishes, unless it has already finished.
    
- After both calls, the two workers are finished.
    

`pthread_join()` returns `0` on success and a nonzero error number on failure.

### Does `pthread_join()` freeze the entire program?

No.

It blocks the **calling thread** until the specified thread finishes.

In our test, the calling thread is the main thread.

The worker threads can continue executing while `main()` is waiting.

### Why is this important for our worker structs?

Because the workers write their results into those structs.

If `main()` reads those fields while workers are still writing them, we could have a data race.

Joining both threads successfully ensures their work has completed and their earlier writes are visible to the joining thread.

That allows `main()` to inspect the completed results safely.

**Remember: joining helps us wait for completion. It does not automatically make arbitrary shared-memory access safe while threads are still running.**

---

## 12. What is a data race?

A data race occurs when multiple threads access the same memory location without appropriate synchronization, at least one access modifies it, and those accesses are not ordered in a way that makes them safe.

In C, data races on ordinary non-atomic objects cause undefined behaviour.

For example, imagine Thread A and Thread B both try to modify the same ordinary variable without synchronization.

That can be unsafe.

### Why separate worker contexts help

We give Thread A its own context and Thread B its own context.

Thread A writes to context A.

Thread B writes to context B.

They aren't modifying each other's result fields.

Meanwhile, the main thread waits for both workers to finish before reading their results.

So the basic ownership pattern is:

```
While workers are running:

Thread A -> writes context A
Thread B -> writes context B

Main    -> does not inspect unfinished results


After both joins succeed:

Main    -> reads context A
Main    -> reads context B
```

This avoids concurrent unsynchronized access to those context fields.

The worker contexts themselves don't need atomic fields when used this way.

**The shared** `**is_builder_active**` **variable is different:** both workers access that same variable, so Kestrel uses an atomic operation to coordinate access.

---

## 13. How does Kestrel's atomic reservation interact with these threads?

Inside `kestrel_topology_builder_create()`, Kestrel uses:

```
bool expected = false;
```

and:

```
atomic_compare_exchange_strong(
    &is_builder_active,
    &expected,
    true
);
```

This operation attempts to change the shared variable from `false` to `true`.

Crucially, the comparison and possible update happen atomically.

That means two competing threads cannot both successfully perform the transition from `false` to `true` before the reservation is released.

### Example execution

Assume the reservation starts as `false`.

Thread A attempts to acquire it.

It succeeds.

```
is_builder_active: false -> true
```

Thread B attempts to acquire it while Thread A's builder is still active.

Its attempt fails because the shared variable is already `true`.

Thread A can return `SUCCESS`.

Thread B returns `INVALID_STATE`.

### Could Thread B win instead?

Absolutely.

The operating system controls scheduling.

We cannot assume which worker gets to execute the atomic operation first.

The valid results are:

||Thread A|Thread B|
|---|---|---|
|Possibility 1|SUCCESS|INVALID_STATE|
|Possibility 2|INVALID_STATE|SUCCESS|

We must accept either outcome.

**The invariant is about the number of successful creations, not which thread wins.**

### An important condition

The successful builder must remain active until both creation attempts have finished.

If the winner immediately destroyed its builder, the other thread might later acquire the released reservation and successfully create another builder.

That would make both creation calls succeed sequentially, without violating the single-active-builder rule.

For this particular test, we deliberately delay destruction until after both workers finish.

---

## 14. The complete Kestrel concurrency test — Conceptual design

This is the full intended sequence for **KES-004 WP-02.3**.

### Preparation

The main thread:

1. Creates two independent worker contexts.
    
2. Initializes both builder pointers to NULL.
    
3. Prepares two thread identifier variables.
    

### Thread creation

The main thread:

4. Creates Thread A and gives it context A.
    
5. Creates Thread B and gives it context B.
    
6. Checks whether both thread-creation operations succeeded.
    

### Worker execution

Each worker:

7. Receives the address of its own context.
    
8. Uses the builder pointer in that context.
    
9. Calls `kestrel_topology_builder_create()`.
    
10. Records the returned creation status.
    
11. Finishes without destroying the builder.
    

### Waiting

The main thread:

12. Waits for Thread A using `pthread_join()`.
    
13. Waits for Thread B using `pthread_join()`.
    
14. Checks that both joins succeeded.
    

### Verification

After both workers are finished, the main thread verifies:

15. Exactly one builder creation returned `SUCCESS`.
    
16. Exactly one creation returned `INVALID_STATE`.
    
17. The successful worker's builder pointer is non-NULL.
    
18. The failed worker's builder pointer remains NULL.
    

### Cleanup

The main thread:

19. Destroys the successful builder.
    
20. Verifies its pointer becomes NULL.
    
21. Attempts another normal builder creation.
    
22. Verifies that this new creation succeeds.
    
23. Destroys the replacement builder.
    

This checks both concurrent reservation behaviour and recovery after destruction.

### Handling thread-creation failure

If one `pthread_create()` call fails, the test cannot assume both workers exist.

It must still properly wait for any thread that did start and clean up any builder that thread created.

Otherwise, the test itself could leak resources or access worker data incorrectly.

---

## 15. Why this test doesn't require both threads to execute at exactly the same instant

Suppose Thread A runs first, creates a builder, and finishes its worker function.

The builder remains allocated and active.

Then Thread B runs.

It attempts creation, sees the reservation is occupied, and returns `INVALID_STATE`.

The test still checks the intended lifecycle invariant.

However, this does **not** prove the test exercised heavy contention at the atomic operation.

For a stronger stress test, we can later coordinate the workers so they begin their attempts at approximately the same time.

A coordinated start increases the opportunity for contention, but still doesn't guarantee both CPUs execute the atomic operation at precisely the same instant.

This is why concurrency tests should be designed around correctness under different possible execution orders, rather than assuming a particular schedule.

---

## 16. Common misconceptions to remember

|Misconception|Correct understanding|
|---|---|
|A worker function is a special kind of C function.|It's an ordinary function supplied to a new thread.|
|Every thread needs a different worker function.|Multiple threads can execute the same function.|
|`pthread_create()` calls the function on the main thread.|It arranges for a new thread to execute the function.|
|The fourth argument is copied into the worker as an entire struct.|A pointer value is passed. The original struct remains where it was.|
|`void *arg` means the worker cannot know the actual data type.|The worker knows the intended type; the general-purpose threading library does not.|
|A thread can't access objects on another thread's stack.|It can access a live object through a valid pointer, subject to proper synchronization.|
|`pthread_create()` waits for the worker.|It does not.|
|`pthread_join()` stops all threads.|It blocks the caller while waiting for one specified thread.|
|`static` makes a global variable private to each thread.|File-scope `static` limits linkage, not thread access.|
|Two threads must literally run simultaneously for a test to count.|Threads may run concurrently through overlapping or interleaved execution.|
|Atomic builder creation makes the entire builder thread-safe.|It only protects the specific shared reservation operation and its lifecycle protocol.|

---

## 17. The entire concept in one mental model

Imagine `main()` is organizing an experiment.

It has two separate folders, A and B, each containing space for a builder pointer and a result.

It hires two workers.

Both workers receive the same instructions:

> Try to create a Kestrel builder, and write down what happened in your folder.

But Worker A receives folder A.

Worker B receives folder B.

Both workers approach the same reservation system.

Only one is allowed to acquire the reservation.

The other must be rejected.

Once both workers have finished, `main()` reads their folders, verifies that exactly one succeeded, and cleans everything up.

The C mechanisms correspond to the story:

|Story|C mechanism|
|---|---|
|Two workers|Two threads|
|Work instructions|Worker function|
|Each worker's folder|Worker context struct|
|Handing over a folder|Passing its address as `void *arg`|
|Hiring a worker|`pthread_create()`|
|Waiting for the worker|`pthread_join()`|
|Reading the completed folders|Inspecting worker contexts|
|Shared reservation|`is_builder_active`|
|Ensuring one winner|`atomic_compare_exchange_strong()`|

---

## 18. Practical reference

**Header:**

```
#include <pthread.h>
```

**Thread identifier:**

```
pthread_t thread;
```

**Worker function shape:**

```
void *worker(void *arg)
```

**Creating a thread:**

```
pthread_create(&thread, NULL, worker, &data);
```

**Waiting for a thread:**

```
pthread_join(thread, NULL);
```

**Compiler/linker option for POSIX threading:**

```
-pthread
```

**Status conventions:**

- `pthread_create()` returns `0` when successful.
    
- `pthread_join()` returns `0` when successful.
    
- Both functions return nonzero error numbers on failure.
    

---

## 19. Where this fits into Kestrel's roadmap

**Current:** KES-004 — WP-02.3: Concurrent Builder Creation Test.

The existing lifecycle implementation uses an atomic reservation to enforce one active builder per process.

The sequential lifecycle tests and allocation-failure test have been written; their final passing results must be confirmed from actual test execution.

The concurrent test is the next implementation task.

After that:

- Repeat the concurrent test across many iterations.
    
- Add coordinated-start testing to exercise contention more strongly.
    
- Run strict compilation and applicable memory/concurrency checks.
    
- Confirm the WP-02 lifecycle contract.
    
- Advance to **WP-03: Private Observation Storage**.
    

WP-03 will introduce internal storage for the topology builder's observations and related discovery information.

---

## 20. What I should remember six months from now

The reason for all of this is remarkably simple.

**I wanted two independently executing threads to call the same Kestrel function, each with its own data, and then inspect the results after both finished.**

To do that:

1. I use a worker function to describe the work.
    
2. I use a struct to hold each worker's data and result.
    
3. I pass each struct's address to `pthread_create()`.
    
4. The new thread receives that address through `void *arg`.
    
5. The worker uses the address to access its own context.
    
6. I use `pthread_join()` to wait for the workers.
    
7. I inspect their completed results and verify the invariant.
    

**A thread is a separate sequence of execution. A worker function tells it what to do. A context tells it what data to work with.** `**pthread_create()**` **starts it.** `**pthread_join()**` **lets me wait for it.**

That is the foundation of our Kestrel concurrency test.