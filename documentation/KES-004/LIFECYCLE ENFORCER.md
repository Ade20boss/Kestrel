# KES-004 — WP-02: Topology Builder Lifecycle

**Subsystem:** Runtime Topology  
**Status:** READY FOR IMPLEMENTATION  
**Implementation owner:** Daniel  
**Primary file:** `kestrel_topology.c`  
**Standard:** C11  
**Prerequisite:** Approved KES-004 Slice 2 interface (A01–A09)

## Objective

Implement the approved single-active-builder lifecycle using C11 atomics, preserving existing pointer ownership, error handling, and transactional failure guarantees.

## Scope

### 1. Process-wide reservation

Introduce a process-wide C11 atomic reservation mechanism.

Required behaviour:

- Only one builder can be live per process.
    
- Reservation acquisition must be atomic.
    
- A second creation attempt must fail with `KESTREL_STATUS_INVALID_STATE` if the reservation is occupied.
    
- The reservation must remain held for the entire builder lifetime.
    
- Successful destruction must release the reservation.
    
- Allocation failure after reservation acquisition must release it.
    

The reservation must not depend solely on checking the caller's output pointer.

### 2. Builder creation

Preserve the existing public signature:

`kestrel_topology_builder_create()`

Required behaviour:

- NULL output-pointer location returns `INVALID_ARGUMENT`.
    
- An already-populated output pointer returns `INVALID_STATE` without changing it.
    
- An occupied process-wide reservation returns `INVALID_STATE`.
    
- Allocation failure returns `OUT_OF_MEMORY`.
    
- Failure leaves the caller's output pointer unchanged.
    
- Successful creation produces a valid, zero-initialized builder.
    
- No second builder may become live before the first is destroyed.
    

### 3. Builder destruction

Preserve:

`kestrel_topology_builder_destroy()`

Required behaviour:

- NULL outer pointers are safe.
    
- Already-NULL builder pointers are safe.
    
- Destroying a live builder frees its owned allocation.
    
- The caller's pointer becomes NULL.
    
- The process-wide reservation is released only after the builder is no longer live.
    
- A subsequent creation can succeed.
    

Do not permit an unsuccessful creation attempt to release another builder's reservation.

### 4. Runtime topology destruction

Preserve the existing `kestrel_runtime_topology_destroy()` behaviour.

Finalization and immutable snapshot ownership are not part of this work package.

## Required tests

1. Creation succeeds when no builder is live.
    
2. Creation with a NULL output-pointer location returns `INVALID_ARGUMENT`.
    
3. Creation with an already-populated output pointer returns `INVALID_STATE` without replacing it.
    
4. Creation of a second builder through a different output pointer returns `INVALID_STATE`.
    
5. Destroying the first builder allows successful creation of another.
    
6. NULL-safe destruction works as specified.
    
7. Injected allocation failure leaves the output unchanged and releases the reservation.
    
8. Repeated create/destroy cycles preserve correct reservation state.
    
9. Two concurrent creation attempts using distinct output locations cannot both succeed.
    
10. Existing Slice 1 lifecycle tests continue to pass.
    

## Acceptance criteria

- The implementation compiles cleanly under strict C11 warnings.
    
- Debug and release configurations pass.
    
- The single-active-builder invariant holds.
    
- Failed creation never leaks the reservation.
    
- Failure does not partially publish a builder.
    
- Existing valid lifecycle behaviour is preserved.
    
- Memory-safety checks pass in the available sanitizer environment.
    

Record the exact test commands and results.

## Explicitly outside this ticket

- Fourteen builder-owned registration arrays.
    
- Source registration.
    
- Physical, execution, memory, and backend observations.
    
- Identity, locator, and relationship registration.
    
- Cross-source reconciliation.
    
- Canonical topology construction.
    
- Transactional finalization.
    
- Immutable topology queries.
    
- Concurrent mutation of one builder.
    

## Completion condition

WP-02 is complete when the lifecycle implementation satisfies the approved contract and the required tests demonstrate correct behaviour.

**Next work package:** WP-03 — Private Observation Storage.