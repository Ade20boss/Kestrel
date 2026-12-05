# Kestrel Topology: Observations, Identities, Locators, Memory, and the Public Header

*A first-principles study note for KES-004, based on the supplied `kestrel_topology.h` and the current Slice 2 design discussion.*

> **Status of this document:** Explanatory reference, **not** an implementation ticket or a new architectural approval. It explains the header exactly as supplied. A08's integration fields are present in the supplied code; A09's memory identity/locator additions have been discussed and agreed in principle but are **not yet present** in that header. None of the canonical reconciliation behavior described here should be mistaken for implemented functionality.

---

## 1. The central problem Kestrel is trying to solve

Different discovery mechanisms can describe the **same machine** in **different ways**.

For example, one GPU might be visible through:

- **Linux sysfs**, which can provide information about a PCI device and its operating-system representation.
- **CUDA**, which can expose a CUDA execution device, a CUDA device UUID, and device properties.
- **Vulkan**, which can expose a Vulkan execution device, a Vulkan device UUID, and memory heaps.
- **Intel Level Zero**, where supported, which can expose execution devices, subdevices, and memory entries.

These mechanisms do not necessarily produce matching names, IDs, object boundaries, or even the same view of the hardware. An API-visible GPU is also not necessarily a one-to-one representation of a physical GPU: a physical device can expose multiple execution targets, and a subdevice may be a subdivision of a larger device.

**Kestrel therefore cannot assume that one discovery report equals one unique physical resource.**

Instead, the approach is:

```text
                  One actual machine
                         |
               Different discovery sources
          _________|_________|___________
         |         |         |           |
       Linux      CUDA     Vulkan     Level Zero
         |         |         |           |
         v         v         v           v
        Source-specific observations and evidence
                         |
                         v
          KES-004 Slice 2: builder storage
           (record, validate, preserve)
                         |
                         v
                Future reconciliation
              (compare claims carefully)
                         |
                         v
                Canonical topology
```

**Slice 2 does not perform the final reconciliation.** It preserves enough trustworthy, source-attributed information for that work to happen later.

### Why isn't there simply one universal ID?

Hardware and software APIs were designed for different purposes. A CUDA UUID, a Vulkan device UUID, a PCI bus address, and a temporary Kestrel observation ID are not interchangeable identifiers. They can be valid and useful *within their own meanings and namespaces*.

A good reconciler must ask:

1. Which resource category is being described—physical device, execution target, or memory domain?
2. Who reported the information?
3. What identity namespace or location namespace does a reported value belong to?
4. What structural relationships were actually reported?
5. Does the evidence support sameness, association, overlap, separation, or **uncertainty**?

**Accuracy includes being able to say “not enough evidence.”** Wrongly merging resources can be worse than temporarily preserving two separate observations.

---

## 2. Five concepts to keep separate

| Concept | Plain-English question | Kestrel example | What it does **not** mean |
|---|---|---|---|
| **Discovery source** | *Who made this report?* | Vulkan source S1 | Not the physical GPU itself |
| **Observation** | *What resource did that source report?* | Execution E1, memory M1 | Not a globally unique or reconciled resource |
| **Identity claim** | *Which resource does the source claim this is?* | Vulkan device UUID attached to E1 | Not automatically comparable to every other UUID namespace |
| **Locator** | *Where/how is the resource addressed within a namespace?* | PCI `0000:01:00.0` or Linux NUMA node 2 | Not necessarily a permanent hardware identity or literal physical address |
| **Relationship** | *How are two observed resources connected?* | `EXECUTION_MEMORY(E1, M1)` | Not proof of exclusive ownership or allocation permissions |

These aren't five kinds of interchangeable names. They record **different facts**.

### A concrete example

Suppose CUDA reports an API-visible GPU E1 with a UUID and PCI address. Linux sysfs reports a physical GPU P1 at the same PCI address.

```text
CUDA discovery source S1                 Linux discovery source S2
    |                                         |
    +-- Execution observation E1             +-- Physical observation P1
    |      (source-local temporary ID)       |      (source-local temporary ID)
    |
    +-- Identity claim: CUDA UUID            +-- Locator: PCI 0000:01:00.0
    |
    +-- Locator: PCI 0000:01:00.0
```

The matching PCI addresses are **useful correlation evidence**. They do not authorize Slice 2 to merge E1 and P1. Moreover, an execution target and a physical device are *different categories of entity*: the right eventual conclusion may be **E1 is backed by P1**, not “E1 and P1 are the same object.”

If separate sources describe the same underlying physical GPU, future reconciliation must compare evidence under explicit rules. It should not make a universal “matching string means matching hardware” assumption.

---

## 3. Identity claim versus locator: the difference that matters

### Identity claim: “Which resource is this?”

An identity claim is a reported identifier intended to distinguish a resource **within a defined identity namespace**.

Examples in your current header:

- NVIDIA physical GPU UUID.
- CUDA device UUID.
- Vulkan device UUID.
- NVIDIA MIG UUID.
- Level Zero device UUID.

An identity is generally more direct evidence of a resource's identity than an incidental address. **But it is not automatically universal.** A claim only means what its defining API/namespace says it means. Two equal values from different identity kinds must not be treated as equivalent without established semantics.

### Locator: “Where or how is it referred to?”

A locator is a location or reference **within a defined addressing/numbering context**.

Examples from the current builder design:

- PCI domain:bus:device.function (BDF), e.g. `0000:01:00.0`.
- Linux DRM device-node numbers (primary or render node).

Examples considered for A09 memory locators:

- Linux NUMA node number.
- Linux CXL region number.
- Vulkan memory-heap index **within a particular Vulkan device's enumeration**.
- Level Zero memory ordinal **within a particular Level Zero device's enumeration**.

A locator is not necessarily a street-address-like physical position. `Vulkan heap 0` is an **API-scoped reference**. `PCI 0000:01:00.0` is a bus-topology address. Both qualify as locators because their meaning depends on a known addressing namespace.

### Why both are evidence rather than automatic answers

Two devices can have superficially matching locator values without being the same resource. For example, two different Vulkan devices can each expose `heap 0` because each device has its own heap-numbering context. One PCI function may also correspond to multiple API-visible execution resources.

Conversely, a resource can have multiple identifiers or locators from different discovery mechanisms.

**Neither matching locator values nor matching UUID-looking bytes are a blanket permission to merge.** Interpretation requires kind, scope, ownership, API semantics, and the resource category being described.

---

## 4. Why a GPU observation does not replace a memory observation

A GPU is a **compute resource**. A memory domain is a **memory resource**. They are not the same thing, and their cardinalities do not have to match.

Imagine one Vulkan GPU execution observation E1 reporting two memory heaps:

```text
                       E1 (execution observation)
                            /             \
                  associated with      associated with
                         /                   \
                 M1 (heap 0)           M2 (heap 1)
```

Kestrel should preserve **one execution observation and two memory observations**, together with two execution-memory relationships *if the source legitimately reports those associations*. It should not invent another GPU just because the GPU exposes another memory heap.

Another important case is an **integrated GPU**. A CPU and integrated GPU may access overlapping or shared physical system memory. Linux may describe a system memory domain while a GPU API exposes a device-visible memory domain backed by some of the same RAM. Those reports do **not** automatically mean the machine has two physically independent pools of RAM.

In Kestrel, this separation makes it possible to record:

- **Execution E1:** an API-visible integrated GPU.
- **Memory M1:** the source-reported memory domain, with its reported category/capacity.
- **`EXECUTION_MEMORY(E1, M1)`:** a reported association.

The relationship **does not by itself assert** that E1 exclusively owns M1, that M1 is dedicated VRAM, or that an allocation with a particular API will succeed.

### Why memory needs its own identity and locator evidence

Imagine Vulkan reports an 8 GB heap M1 and Level Zero reports an 8 GB entry M2. Those are initially **two observations**, not necessarily **16 GB of independent physical memory**. They might describe overlapping storage, different allocation domains, or distinct resources. Equal capacity is not an identity.

If a memory source provides a **real memory identity**—for example, a persistent-memory namespace UUID—it can be attached to the memory observation as an identity claim.

If it provides a **memory locator**—for example, Linux NUMA node 2 or Vulkan heap 0 under execution observation E1—that can also be preserved. But a heap index is not a UUID, and a NUMA node number is not a DIMM serial number.

**Memory observation = a reported domain. Memory identity = which named resource it claims to be. Memory locator = its external reference/address. Execution-memory relationship = an association with an execution resource.**

---

## 5. Two layers of Kestrel IDs: observation IDs versus canonical IDs

This is essential for reading the supplied header correctly.

### Builder-local observation IDs

Defined in **`kestrel_topology_builder.h`**, which is a separate header:

- `kestrel_discovery_source_id_t`
- `kestrel_physical_observation_id_t`
- `kestrel_execution_observation_id_t`
- `kestrel_memory_observation_id_t`
- `kestrel_backend_observation_id_t`

These are temporary references to things the **builder recorded**. They are not claims about hardware identity and are not guaranteed to remain meaningful outside that builder.

### Canonical topology IDs

Defined in the supplied **`kestrel_topology.h`**:

- `kestrel_physical_device_id_t`
- `kestrel_execution_target_id_t`
- `kestrel_backend_instance_id_t`
- `kestrel_memory_space_id_t`

These name entities in a **canonical/runtime topology representation**. Their existence in the public header does not mean Slice 2 already constructs them.

For example, temporary execution observation ID `E1` is not the same namespace as canonical execution target ID `1`, even if their `uint32_t value` fields happen to contain the same number. The wrapper structs prevent many accidental cross-category mistakes at compile time.

---

# Part II — Understanding Your Exact `kestrel_topology.h`

The following explanations refer to the header you supplied, **not** an imagined later revision.

## 6. Include guard and standard headers

```c
#ifndef KESTREL_TOPOLOGY_H
#define KESTREL_TOPOLOGY_H

#include "kestrel_core.h"
#include <stdbool.h>
#include <stdint.h>
```

- The **include guard** prevents the same header from being processed more than once within one translation unit.
- `kestrel_core.h` supplies shared Kestrel declarations such as `kestrel_status_t`.
- `<stdbool.h>` supplies `bool`; `<stdint.h>` supplies fixed-width types such as `uint32_t`, `uint64_t`, and `uint8_t`.

The matching `#endif` closes the guard at the end of the file.

## 7. Name and identity storage limits

```c
#define KESTREL_MAX_TOPOLOGY_NAME 128
#define KESTREL_MAX_VENDOR_NAME 64
#define KESTREL_MAX_IDENTITY_BYTES 64
```

These are **storage capacities**, not hardware limits.

- A topology name is stored in a 128-byte character array.
- A vendor name is stored in a 64-byte character array.
- An identity's raw payload has room for up to 64 bytes.

For a null-terminated C string, the null terminator also occupies a byte. A string of 128 visible bytes would **not** fit as a null-terminated string in `char name[128]`. Registration code must validate/copy accordingly.

A 16-byte UUID does **not** become a 64-byte identity just because the storage array is 64 bytes. The `length` field below determines how many bytes are meaningful.

## 8. Opaque builder and runtime topology types

```c
typedef struct kestrel_topology_builder kestrel_topology_builder_t;
typedef struct kestrel_runtime_topology kestrel_runtime_topology_t;
```

These are **forward declarations** of incomplete struct types. Callers may hold pointers to them, but this header does not expose their internal fields or sizes.

Why this matters:

- The builder implementation can change its private storage without forcing every user of the public header to know about arrays/capacity counters.
- Users interact with the builder through functions rather than directly changing internal invariants.
- A runtime topology can have a different internal representation from a discovery builder.

The types having different names is not cosmetic: **the builder's observation store and the final runtime topology have different jobs**.

## 9. Four typed canonical identifiers

```c
typedef struct { uint32_t value; } kestrel_physical_device_id_t;
typedef struct { uint32_t value; } kestrel_execution_target_id_t;
typedef struct { uint32_t value; } kestrel_backend_instance_id_t;
typedef struct { uint32_t value; } kestrel_memory_space_id_t;
```

Your real source writes these as multi-line structs; the compact lines above show the same field/type relationships.

Each wraps a `uint32_t`, but each is a **different C struct type**. This is stronger than aliasing all IDs to `uint32_t` because a function expecting a `kestrel_memory_space_id_t` cannot silently accept a `kestrel_execution_target_id_t` struct value as an interchangeable type.

The approved ID convention reserves **value 0 as invalid**. These are canonical IDs, distinct from the temporary observation-ID namespace.

## 10. Compute class: what kind of computation resource?

```c
typedef enum
{
    KESTREL_COMPUTE_CLASS_INVALID = 0,
    KESTREL_COMPUTE_CLASS_CPU,
    KESTREL_COMPUTE_CLASS_GPU,
    KESTREL_COMPUTE_CLASS_ACCELERATOR,
    KESTREL_COMPUTE_CLASS_UNKNOWN
} kestrel_compute_class_t;
```

- **CPU / GPU / ACCELERATOR:** broad compute categories.
- **UNKNOWN:** a legitimate state when a resource exists but its category is not established.
- **INVALID:** reserved for invalid/uninitialized state, not “I don't know.”

**Unknown versus invalid** is an important pattern in this design. Unknown means the system explicitly represents uncertainty; invalid means the value should not be accepted as a proper classification.

## 11. GPU integration class: an A08 extension

```c
typedef enum
{
    KESTREL_GPU_INTEGRATION_INVALID = 0,
    KESTREL_GPU_INTEGRATION_UNKNOWN,
    KESTREL_GPU_INTEGRATION_INTEGRATED,
    KESTREL_GPU_INTEGRATION_NON_INTEGRATED
} kestrel_gpu_integration_t;
```

This answers: **Is the GPU reported or resolved as integrated with the host?**

- `INTEGRATED`: integrated.
- `NON_INTEGRATED`: reported not integrated; deliberately not an unconditional synonym for “has dedicated VRAM.”
- `UNKNOWN`: not established.
- `INVALID`: improper/uninitialized field value.

A08 has **two different placements**:

1. **Observation descriptors** (`kestrel_topology_builder.h`) preserve **what a particular source reports** about physical or execution observations.
2. **Canonical entities** (this header) provide space for a **resolved classification** when reconciliation is eventually implemented.

The canonical classification cannot simply be copied from the first source that reports it if sources disagree. A future reconciliation rule is needed. This enum alone does not determine memory sharing, allocation capabilities, or accessible capacity.

## 12. Backend family: which execution interface?

```c
typedef enum
{
    KESTREL_BACKEND_FAMILY_INVALID = 0,
    KESTREL_BACKEND_FAMILY_SCALAR,
    KESTREL_BACKEND_FAMILY_AVX2,
    KESTREL_BACKEND_FAMILY_VULKAN,
    KESTREL_BACKEND_FAMILY_CUDA,
    KESTREL_BACKEND_FAMILY_LEVEL_ZERO
} kestrel_backend_family_t;
```

This describes an **execution backend family**, not the identity of hardware.

For example, one physical GPU might expose both CUDA and Vulkan execution interfaces. `LEVEL_ZERO` is the A07 addition already visible in the supplied code. Having the enum does **not** mean a working Level Zero adapter or compute backend has been implemented.

Likewise, a **discovery source** and a **backend family** are separate concepts: one describes *where observation data came from*; the other names an execution-interface family.

## 13. Memory kind: what sort of memory domain?

```c
typedef enum
{
    KESTREL_MEMORY_KIND_INVALID = 0,
    KESTREL_MEMORY_KIND_SYSTEM,
    KESTREL_MEMORY_KIND_DEVICE_LOCAL,
    KESTREL_MEMORY_KIND_UNKNOWN
} kestrel_memory_kind_t;
```

- `SYSTEM`: reported system-memory domain.
- `DEVICE_LOCAL`: reported device-local domain; **do not automatically infer physically separate VRAM**.
- `UNKNOWN`: location/category cannot be established from the report.
- `INVALID`: invalid/uninitialized.

This type does not encode bandwidth, latency, whether host access is allowed, current free capacity, or the set of allocation APIs permitted to use the domain. Those are separate issues.

## 14. Identity kinds: namespaces matter

```c
typedef enum
{
    KESTREL_IDENTITY_KIND_INVALID = 0,
    KESTREL_IDENTITY_KIND_NVIDIA_GPU_UUID,
    KESTREL_IDENTITY_KIND_CUDA_DEVICE_UUID,
    KESTREL_IDENTITY_KIND_VULKAN_DEVICE_UUID,
    KESTREL_IDENTITY_KIND_NVIDIA_MIG_UUID,
    KESTREL_IDENTITY_KIND_LEVEL_ZERO_DEVICE_UUID,
} kestrel_identity_kind_t;
```

This enum is a **tag** describing how to interpret an identity payload. It prevents a generic `bytes` array from becoming a meaningless untyped string.

A CUDA device UUID and a Vulkan device UUID can both be 16 bytes yet belong to **different semantic namespaces**; identical lengths do not guarantee identical meanings. NVIDIA GPU UUID and MIG UUID are also not automatically the same kind of object.

**A09 note:** The supplied enum does **not yet include** memory-specific identity kinds (such as the proposed NVDIMM namespace UUID and CXL persistent-region UUID). The separate memory identity *metadata struct* below exists, but it is not evidence that current code already records those memory identities.

## 15. Canonical physical device

```c
typedef struct
{
    kestrel_physical_device_id_t id;
    kestrel_compute_class_t compute_class;
    char name[KESTREL_MAX_TOPOLOGY_NAME];
    char vendor[KESTREL_MAX_VENDOR_NAME];
    kestrel_gpu_integration_t gpu_integration;
} kestrel_physical_device_t;
```

This represents Kestrel's **canonical physical compute resource**, such as a CPU or GPU.

- `id` is the canonical physical-device ID.
- `compute_class` is its broad resource class.
- `name` and `vendor` are descriptive fields.
- `gpu_integration` is the eventual resolved integration classification (A08).

A physical GPU is not necessarily the same as a single execution target. One physical resource may be exposed through several APIs and possibly through several subtargets.

## 16. Canonical execution target

```c
typedef struct
{
    kestrel_execution_target_id_t id;
    kestrel_compute_class_t compute_class;
    char name[KESTREL_MAX_TOPOLOGY_NAME];
    kestrel_gpu_integration_t gpu_integration;
} kestrel_execution_target_t;
```

This represents **a compute target exposed for execution**, rather than necessarily a distinct physical chip.

Examples include a device exposed through Vulkan, CUDA, or Level Zero, and a Level Zero subdevice. A future reconciler needs to decide how source-specific reports map into canonical targets. The inclusion of `gpu_integration` allows a target's classification to be represented even if its physical backing is not fully established.

**Physical device = hardware reality being represented. Execution target = unit exposed to execute work.**

## 17. Canonical backend instance

```c
typedef struct
{
    kestrel_backend_instance_id_t id;
    kestrel_backend_family_t family;
    kestrel_execution_target_id_t execution_target_id;
} kestrel_backend_instance_t;
```

This records that a backend instance belongs to an **execution target** of a particular backend family.

Notice `execution_target_id` is the **canonical** ID type. The *builder* uses an `execution_observation_id` in its backend **observation descriptor**, because the builder has not reconciled observations into final targets.

Do not confuse storing a backend instance in a topology representation with the actual code needed to initialize and run that backend.

## 18. Canonical memory space

```c
typedef struct
{
    kestrel_memory_space_id_t id;
    kestrel_memory_kind_t kind;
    char name[KESTREL_MAX_TOPOLOGY_NAME];
    bool capacity_known;
    uint64_t capacity_bytes;
} kestrel_memory_space_t;
```

A memory space is represented **independently** of physical devices and execution targets.

- `id`: canonical memory-space reference.
- `kind`: system/device-local/unknown classification.
- `name`: descriptive label.
- `capacity_known`: whether an applicable capacity value is known.
- `capacity_bytes`: that value when known.

This is why your topology can represent one compute target connected to several memory domains, or multiple execution targets associated with one memory domain, without duplicating memory as if it were exclusively owned.

### Why `capacity_known` exists

`capacity_bytes == 0` should not have to mean both **genuine zero capacity** and **capacity unavailable**. The boolean makes the epistemic distinction explicit. Registration and later canonicalization need to preserve what was actually reported, not invent capacity by guessing.

## 19. Three canonical topology relationship structs

### Physical backing

```c
typedef struct
{
    kestrel_execution_target_id_t execution_target_id;
    kestrel_physical_device_id_t physical_device_id;
} kestrel_physical_execution_relation_t;
```

This describes **an execution target backed by a physical device**.

Example: canonical execution target E1 is backed by canonical physical GPU P1. It is an association between *different kinds of resources*, not equality.

### Execution hierarchy

```c
typedef struct
{
    kestrel_execution_target_id_t child_target_id;
    kestrel_execution_target_id_t parent_target_id;
} kestrel_execution_hierarchy_relation_t;
```

This describes an execution target being a **subtarget of another execution target**. For example, a Level Zero subdevice under a Level Zero root device.

Both endpoints must be **execution target** IDs. A hierarchy relationship does not automatically prove that each subtarget has separate physical hardware.

### Execution-memory association

```c
typedef struct
{
    kestrel_execution_target_id_t execution_target_id;
    kestrel_memory_space_id_t memory_space_id;
} kestrel_execution_memory_relation_t;
```

This represents an **association** between an execution target and a memory space.

It does not automatically mean ownership, exclusivity, physical locality, full read/write accessibility, or guaranteed allocation support. It is deliberately broad enough to preserve topology relationships without inventing unsupported semantics.

**Important difference between layers:** These three structs use **canonical IDs**. The builder's analogous registration functions take **temporary observation IDs** and same-source evidence.

## 20. Identity payload representation

```c
typedef struct
{
    kestrel_identity_kind_t identity_kind;
    uint8_t length;
    uint8_t bytes[KESTREL_MAX_IDENTITY_BYTES];
} kestrel_identity_value_t;
```

This is a **tagged, length-delimited byte payload**.

- `identity_kind` says *what namespace/representation these bytes belong to*.
- `length` says *how many bytes are meaningful*.
- `bytes` is the fixed-size storage buffer.

Examples: a binary 16-byte API UUID uses `length = 16`; some other kinds use a different specified representation. **Do not compare all 64 bytes indiscriminately**, because the meaningful payload may be shorter. Also do not infer equality across different `identity_kind` tags simply because the payloads look alike.

This type describes how identity information is **represented**, not the complete validation logic for each kind. Slice 2 registration must validate lengths and formats according to the approved identity rules.

## 21. Canonical identity metadata for three resource categories

```c
typedef struct
{
    kestrel_physical_device_id_t physical_device_id;
    kestrel_identity_value_t identity;
} kestrel_physical_identity_metadata_t;

typedef struct
{
    kestrel_execution_target_id_t execution_target_id;
    kestrel_identity_value_t identity;
} kestrel_execution_identity_metadata_t;

typedef struct
{
    kestrel_memory_space_id_t memory_space_id;
    kestrel_identity_value_t identity;
} kestrel_memory_identity_metadata_t;
```

Each structure connects **an identity claim** to **the canonical resource category that owns it**:

- A physical-device identity belongs to a physical device.
- An execution-device identity belongs to an execution target.
- A memory identity belongs to a memory space.

Why isn't this one generic struct containing an arbitrary `uint32_t owner`? Because typed owners make it harder to accidentally attach an execution-target identity to a memory-space ID.

### The memory-identity caveat

The **presence of `kestrel_memory_identity_metadata_t` does not mean memory identity registration is already implemented.** In the supplied header, `kestrel_identity_kind_t` has no memory-specific kinds, and the previously reviewed builder header still has no `register_memory_identity()` declaration. That is precisely one of the gaps motivating **A09**.

A genuine memory identity might name an NVDIMM namespace or a persistent CXL region. It need not identify an entire physical memory module. The *meaning of the identity namespace* determines what sameness can legitimately be inferred.

## 22. Builder and runtime topology lifecycle declarations

```c
kestrel_status_t kestrel_topology_builder_create(kestrel_topology_builder_t **builder);

void kestrel_topology_builder_destroy(kestrel_topology_builder_t **builder);

void kestrel_runtime_topology_destroy(kestrel_runtime_topology_t **topology);
```

`create()` returns **status**, while the created builder pointer is written through the pointer-to-pointer `builder` argument. These are independent channels: a function can return a status and write an output through an argument.

`destroy()` also receives a pointer-to-pointer so it can release the object and set the caller's pointer to `NULL`.

The runtime-topology destroy function is separate because a finalized topology is a different kind of object from the builder that collected observations.

**Approved lifecycle goal, not a claim about this header alone:** KES-004 Slice 2 requires at most one live builder per process via a C11 atomic reservation. The public declaration does not enforce that by itself; the `.c` implementation must do so.

---

# Part III — How the Builder Uses These Public Concepts

## 23. Why `kestrel_topology_builder.h` is separate

The supplied file is **`kestrel_topology.h`**, which primarily defines canonical topology *representations*, identity-value types, and lifecycle declarations.

The separate builder header declares the **temporary observation ID types**, **source and observation descriptors**, **locators**, and **registration functions**. This separation matters:

| Header | Purpose |
|---|---|
| `kestrel_topology.h` | Common/canonical topology types and lifecycle declarations |
| `kestrel_topology_builder.h` | Inputs for recording source-specific observations and evidence |
| `kestrel_topology.c` | Private builder/runtime implementation (eventually arrays, validation, reservation, cleanup) |

As of the code discussed, Slice 2's registration/storage machinery is still work to implement. Declaring a function or type does not mean it already works.

## 24. Conceptual order in which a source reports topology

A source might:

1. Register itself, obtaining a temporary source ID S1.
2. Register a physical device P1, execution target E1, or memory domain M1 **as applicable**.
3. Attach any identity claims to the existing observation that owns them.
4. Attach any locators to the existing observation that owns them.
5. Register relationships supported by the source's evidence, e.g. `BACKED_BY(E1, P1)` or `EXECUTION_MEMORY(E1, M1)`.

Not every source must report all categories. Not every observation must have an identity or locator. Registration must preserve provenance and reject illegal cross-source endpoint combinations under the approved Slice 2 contract.

### Why input and output IDs differ

When registering a **new observation**, an output pointer receives a **newly assigned ID**. When attaching evidence to an **existing observation**, the source and owner IDs are **inputs passed by value**, because the caller already knows them; they do not need mutation.

For example, the builder needs an existing `reporting_source_id` to know who supplied E1, but it must write the newly generated `output_id` back to the caller.

## 25. Canonicalization is not “make duplicate rows disappear”

A future reconciler must make distinctions such as:

- Two reports describe the **same physical GPU**.
- Two distinct execution targets are **backed by the same physical GPU**.
- One execution target is **a subtarget of another**.
- Two memory observations describe **different logical domains with overlapping physical backing**.
- Available evidence is **insufficient or contradictory**.

A PCI address match can suggest association. A device UUID can be meaningful in its namespace. A memory heap index tells us which device-local enumeration entry was reported. None of these facts should trigger indiscriminate merging.

---

# Part IV — Current Decisions and Where Implementation Resumes

## 26. What is approved versus what is still work

| Item | Status relative to the supplied code |
|---|---|
| A07: `KESTREL_BACKEND_FAMILY_LEVEL_ZERO` | Present in this header; backend implementation not implied |
| A08: GPU integration enum | Present |
| A08: integration field in canonical physical and execution structs | Present and explicitly approved |
| A08: integration field in physical/execution **observation descriptors** | Approved; shown in the previously reviewed builder header, not in this file |
| A09: memory identity evidence and registration | Discussed as a Slice 2 addition; not present in the supplied header/API yet |
| A09: optional scoped memory locators | Design direction agreed: **kind + value**, with **explicit execution scope only for device-enumeration kinds**; not present in this header yet |
| A09: 14 arrays and 14 registration operations | Planned outcome *if the A09 contract is incorporated*; not yet implemented |
| Cross-source reconciliation | Future work; not part of Slice 2 registration |

### What the proposed A09 means in one paragraph

When a memory observation exists, Kestrel should be able to attach genuine memory identity evidence (e.g. an NVDIMM namespace UUID when one is available) and meaningful memory-location evidence (e.g. Linux NUMA node 2). A Vulkan heap index or Level Zero memory ordinal must additionally record **which execution observation's device enumeration** gives the index its meaning. Linux NUMA and CXL region locators do **not** require an execution-device scope. None of these locators automatically creates an execution-memory relationship or merges observations.

In the previously discussed A09 direction, the initial memory locator kinds were Linux NUMA node, Linux CXL region, Vulkan memory heap, and Level Zero local-memory ordinal; proposed memory identity kinds included NVDIMM namespace UUID and CXL persistent-region UUID. They require finalized public definitions, validation, tests, and documentation before the storage implementation uses them.

## 27. Next engineering checkpoint

Because A08 is finished, the next **design-to-code** step is to incorporate the A09 declarations and evidence-storage contract into `kestrel_topology.h` / `kestrel_topology_builder.h` without modifying unrelated topology categories.

After a review of those header updates, continue with the **C11 single-active-builder lifecycle**, then the independent builder-owned observation/evidence arrays and registration operations, preserving the existing atomic-registration and source-ownership rules.

**Practical mental shortcut:**

> **Observe first. Identify or locate when evidence exists. Connect related observations when the source can support the relationship. Reconcile later—carefully.**

---

## Glossary

**API-visible execution target:** A compute unit a software API exposes for execution; not necessarily a whole physical chip.

**Canonical topology:** Kestrel's eventual internally reconciled resource model, distinct from raw source reports.

**Discovery source:** A mechanism such as CUDA or Linux sysfs that supplies observations.

**Identity namespace:** The rules determining which resource an identity value names and how to compare it.

**Locator namespace/scope:** The context in which a location or numbered reference is meaningful; for example, Vulkan heap 0 *on a particular Vulkan device*.

**Observation:** A source's report that a resource or domain exists, recorded under a temporary builder-local ID.

**Provenance:** Knowledge of the reporting discovery source and relevant ownership/namespace context for evidence.

**Reconciliation:** Later reasoning that determines which reports refer to the same canonical resource, which are merely related, and which remain uncertain.

**Structural relationship:** A source-reported connection between observed categories, such as execution-to-physical backing or execution-to-memory association.

**Temporary observation ID:** A builder-local bookkeeping identifier, not an external UUID and not a canonical topology ID.

---

*End of study note. The header explained is the version supplied in the conversation with A08 already incorporated. This document does not alter any production C source.*
