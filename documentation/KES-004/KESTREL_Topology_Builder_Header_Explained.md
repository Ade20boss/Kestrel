# Kestrel Topology Builder — The Complete Six-Month Reference

**Companion to:** `kestrel_topology_builder.h`  
**Snapshot reviewed:** 13 October 2026, the 536-line header supplied for this guide  
**Design context:** KES-004, Slice 2 — discovery observation storage and registration; includes approved A07 (Level Zero), A08 (GPU integration), and A09 (memory identities and locators)  
**Purpose:** Reopen this guide months from now and understand *why every type and declaration exists, what it represents, how to use it, and what it deliberately does not promise.*

> **Read this first:** The header is a **public contract**, not a completed discovery engine. It declares how callers register facts reported by discovery sources. Slice 2 stores source-specific evidence. **It does not discover devices itself, decide which observations represent the same real hardware, allocate device memory, or execute kernels.** Reconciliation, hardware adapters and execution capability handling are later work.
>
> **Snapshot rule:** This document explains the uploaded header *as written*, while separately identifying the approved intended registration behavior. It does not claim that declarations alone are implemented or that a comment in the header creates an enforced invariant. If the code changes after this date, compare it with the captured header in the appendix.

---

## Quick navigation

1. [The whole architecture in 90 seconds](#1-the-whole-architecture-in-90-seconds)
2. [Why source-specific observation matters](#2-why-source-specific-observation-matters)
3. [The four questions: observation, identity, locator, relationship](#3-the-four-questions-observation-identity-locator-relationship)
4. [The five things the builder records](#4-the-five-things-the-builder-records)
5. [Header map and dependencies](#5-header-map-and-dependencies)
6. [Discovery and locator enums](#6-discovery-and-locator-enums)
7. [Five strongly typed temporary IDs](#7-five-strongly-typed-temporary-ids)
8. [Physical PCI and Linux DRM locators](#8-physical-pci-and-linux-drm-locators)
9. [Memory locators and their scope](#9-memory-locators-and-their-scope)
10. [Five observation descriptors](#10-five-observation-descriptors)
11. [Three locator descriptors](#11-three-locator-descriptors)
12. [Function signatures: pointers and ownership](#12-function-signatures-pointers-and-ownership)
13. [All 14 registration functions, individually](#13-all-14-registration-functions-individually)
14. [The three structural relationships](#14-the-three-structural-relationships)
15. [A worked two-GPU example](#15-a-worked-two-gpu-example)
16. [A worked shared-memory example](#16-a-worked-shared-memory-example)
17. [A worked memory locator example](#17-a-worked-memory-locator-example)
18. [Identity and locator validation rules](#18-identity-and-locator-validation-rules)
19. [What the private builder must eventually store](#19-what-the-private-builder-must-eventually-store)
20. [Error handling and atomic registration](#20-error-handling-and-atomic-registration)
21. [Lifecycle, concurrency and boundaries](#21-lifecycle-concurrency-and-boundaries)
22. [Comments in the header that need careful interpretation](#22-comments-in-the-header-that-need-careful-interpretation)
23. [Where A07, A08 and A09 fit](#23-where-a07-a08-and-a09-fit)
24. [What not to infer from topology observations](#24-what-not-to-infer-from-topology-observations)
25. [Implementation and test checklist](#25-implementation-and-test-checklist)
26. [Six-month memory refresh](#26-six-month-memory-refresh)
27. [Glossary](#27-glossary)
28. [Appendix: exact uploaded header](#appendix-exact-uploaded-header)

---

## 1. The whole architecture in 90 seconds

A machine can be described by many software interfaces: the CPU discovery path, Linux sysfs, CUDA, Vulkan, NVIDIA NVML, Intel Level Zero, and others. Those interfaces do **not** necessarily describe hardware at the same level of abstraction. A GPU can appear as a physical PCI device, a CUDA execution target, a Vulkan device and one or more memory heaps. A single device may be observed repeatedly. Different targets may share physical memory. Some information may be missing or contradictory.

Kestrel's answer is to **record each source's observations without prematurely merging them**:

```text
             DISCOVERY SOURCES (not yet implemented here)
       HOST_CPU  LINUX_SYSFS  CUDA  VULKAN  NVML  LEVEL_ZERO
                         | source-specific reports
                         v
               KESTREL TOPOLOGY BUILDER — Slice 2
                  one append-only evidence ledger

    SOURCE       OBSERVATION        IDENTITY / LOCATOR        RELATION
      S1       P1: physical      UUID claim, PCI address      E1 -> P1
      S2       E1: execution     API UUID, PCI address        E1 -> M1
      S2       M1: memory        heap index scoped to E1     E2 -> M1
      S2       B1: backend       (backend family)            E2 -> E1

                         | later stage, not Slice 2
                         v
                 RECONCILIATION
       Evaluate evidence, preserve uncertainty, construct
                 CANONICAL RUNTIME TOPOLOGY
                         | later still
                         v
             CAPABILITY / EXECUTION / PLANNING
```

**Remember:** `P1`, `E1`, `M1`, `B1`, `S1` are examples of separate **builder-local temporary ID namespaces**. They are not globally meaningful, not durable device identifiers and not canonical runtime-topology IDs.

The builder's responsibility is fundamentally epistemic: **what did each reporting mechanism claim, about which observation, and how did it relate those observations?** Its responsibility is *not* to turn every claim into unquestionable hardware truth.

## 2. Why source-specific observation matters

### Why there is no single reliable universal device ID

Some technologies expose UUIDs; some expose PCI bus addresses; others expose DRM device numbers; still others expose API-local enumeration indices. An identifier may be meaningful only inside the namespace, API, device or system that issued it. The same hardware can have several representations, and two apparent matches are not automatically proof of equality.

Take an illustrative physical GPU:

| Reporting path | Possible observation                | Possible evidence                             |
| -------------- | ----------------------------------- | --------------------------------------------- |
| Linux sysfs    | Physical PCI GPU                    | PCI domain/bus/device/function                |
| CUDA Driver    | CUDA-visible execution target       | CUDA UUID, PCI address                        |
| Vulkan         | Vulkan-visible execution target     | Vulkan device UUID, PCI address, heap indices |
| NVML           | Physical or partition-related facts | NVIDIA UUID, MIG-related identifiers          |

Even if the same PCI address appears in several reports, it may identify the underlying function while the execution observations describe *different API surfaces* over that function. Those execution targets should not simply vanish into one record.

### Three non-negotiable ideas

1. **Provenance:** retain the source that reported the claim.
2. **No eager cross-source deduplication:** independent observations remain separate during Slice 2 registration.
3. **Honest uncertainty:** a later reconciler must be allowed to conclude *unknown / insufficient evidence* instead of manufacturing a match.

The design deliberately separates **collecting** evidence from **interpreting** it. That separation is why registration is relatively mechanical and reconciliation can be sophisticated later.

## 3. The four questions: observation, identity, locator, relationship

This is the conceptual core of the header.

| Concept | Question | Example | Important limitation |
| --- | --- | --- | --- |
| **Observation** | What resource did a source report? | Vulkan reports memory heap M1 | The observation is a report, not yet a canonical resource |
| **Identity evidence** | Which resource does the source claim it is? | CUDA device UUID on E1 | Identity namespaces and semantics matter |
| **Locator evidence** | Where/how is it addressed in some numbering system? | PCI `0000:01:00.0`, Vulkan heap `0` | A location/index is not necessarily a stable or globally unique identity |
| **Relationship** | How does the source connect its observations? | E1 is backed by P1; E1 associated with M1 | The relation does not create ownership, access permission or physical equivalence |

Neither identity nor locator is a substitute for an observation: **both must be attached to a reported resource**. Neither alone necessarily proves that two source observations refer to the same physical resource.

### Identity: UUID-like evidence

The common header `kestrel_topology.h` defines `kestrel_identity_value_t` with an identity kind, byte length and inline byte array. The kind determines the identity's namespace and permitted owner category. Relevant existing categories include NVIDIA GPU UUID, CUDA device UUID, Vulkan device UUID, NVIDIA MIG UUID and Level Zero device UUID. The A09 design also requires NVDIMM namespace UUID and CXL persistent-region UUID for **memory** observations; verify that those members appear in the actual common header used when compiling.

### Locator: address or enumeration position

PCI BDF and DRM numbers locate *device observations*. Linux NUMA node numbers, Linux CXL region numbers, Vulkan heap indices and Level Zero local-memory ordinals locate *memory observations*. Each kind has its own interpretation. An index only makes sense in its correct scope.

### Relationship: reported edges

Three kinds are declared: execution backed by physical device; execution subtarget of execution parent; execution associated with memory. **Relationships are evidence of how a source described things**, not evidence that Kestrel can allocate from or execute on them.

## 4. The five things the builder records

There are **five observation / source categories**:

| Category | Builder ID type | What it represents |
| --- | --- | --- |
| Discovery source | `kestrel_discovery_source_id_t` | The reporting mechanism (`VULKAN`, `LINUX_SYSFS`, etc.) |
| Physical observation | `kestrel_physical_observation_id_t` | Hardware understood as a physical CPU/GPU/accelerator device |
| Execution observation | `kestrel_execution_observation_id_t` | A compute resource exposed through a particular execution interface |
| Memory observation | `kestrel_memory_observation_id_t` | A reported memory space/domain/heap/region |
| Backend observation | `kestrel_backend_observation_id_t` | A backend-family observation associated with an execution target |

**Physical device ≠ execution target ≠ memory space ≠ backend.** One GPU may yield a physical observation, multiple API execution observations and multiple memory observations; a backend family describes how Kestrel would address an execution interface, not a separate piece of silicon.

An integrated GPU and a CPU may be associated with overlapping system memory; a discrete GPU may expose multiple memory heaps. This explains why `register_memory_observation()` exists independently of `register_execution_observation()`.

## 5. Header map and dependencies

The header has an inclusion guard and includes:

```c
#include "kestrel_core.h"
#include "kestrel_topology.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
```

- **`kestrel_core.h`** supplies `kestrel_status_t` and status constants such as `SUCCESS`, `INVALID_ARGUMENT`, `INVALID_STATE`, `OUT_OF_MEMORY` and `LIMIT_EXCEEDED`.
- **`kestrel_topology.h`** supplies the opaque builder type and shared enums/structs: compute class, GPU integration, backend family, memory kind, identity value, name/identity capacities and eventually canonical runtime topology types.
- **`stdbool.h`** supplies `bool`; **`stdint.h`** supplies `uint8_t`, `uint32_t`, `uint64_t`. **`stddef.h`** supplies e.g. `size_t` and `NULL`, although the public declarations shown here do not directly use `size_t`.
- **The inclusion guard** prevents multiple definitions from repeated inclusion in a translation unit.

Most importantly, **this file declares functions, not their C bodies**. The lifecycle create/destroy prototypes live in `kestrel_topology.h`; the registration prototypes live here. Keep the boundary in mind whenever you inspect implementation status.

A reading map of the uploaded file:

| Source section | Main contents |
| --- | --- |
| 1 (lines ~37–111) | Discovery source, DRM and locator enums |
| 2 (~113–176) | Five temporary IDs and device-scoped memory locator |
| 3 (~178–261) | PCI, DRM and tagged locator values |
| 4 (~263–349) | Five descriptors passed when registering observations |
| 5 (~351–372) | Three owner-specific locator descriptors |
| 6 (~392–401) | Register a discovery source |
| 7 (~402–437) | Register four resource observation types |
| 8 (~438–458) | Physical and execution identity registration |
| 9 (~459–504) | Three structural relationship registrations |
| 10 (~505–535) | Physical/execution locators and A09 memory identity/locator registration |

The final two functions are **memory operations even though they currently appear under the header's “DEVICE LOCATOR EVIDENCE REGISTRATION” heading**. This is an organization/comment issue, not a typing issue.

## 6. Discovery and locator enums

### `kestrel_drm_node_kind_t`

```c
KESTREL_DRM_NODE_KIND_INVALID = 0
KESTREL_DRM_NODE_KIND_PRIMARY
KESTREL_DRM_NODE_KIND_RENDER
```

Linux DRM commonly exposes **primary device nodes** (`/dev/dri/cardN`) and **render nodes** (`/dev/dri/renderDN`). The `node_kind` tells Kestrel which node class a later `major:minor` pair describes. The suffix `N` in a device filename is not itself the exact representation being stored: the `kestrel_drm_locator_t` holds numeric Linux device numbers.

### `kestrel_discovery_source_kind_t`

```text
INVALID        — sentinel, never a real source
HOST_CPU       — host CPU discovery
LINUX_SYSFS    — Linux sysfs discovery
X86_CPUID      — x86 CPUID instruction-based discovery
CUDA_DRIVER    — NVIDIA CUDA Driver API
VULKAN         — Vulkan API
NVIDIA_NVML    — NVIDIA Management Library
LEVEL_ZERO     — Intel Level Zero API
```

This enum means **which reporting mechanism produced the record**; it does *not* identify hardware. It is also **not** the execution backend enum (`kestrel_backend_family_t`). A source and a backend may concern the same software ecosystem but play different roles: *discovery provenance* versus *backend family*.

Current approved design: a given source **kind** may be registered at most once within a builder; it may report many resource observations. Source registration is not an opportunity to merge anything.

### `kestrel_locator_kind_t` — physical / execution locators

- `INVALID = 0`: no valid locator type.
- `PCI_BDF`: PCI bus address, format `domain:bus:device.function`.
- `LINUX_DRM_DEVICE`: Linux DRM device-node coordinates (primary or render, major, minor).

It selects the appropriate member in `kestrel_locator_value_t`.

### `kestrel_memory_locator_kind_t` — memory locators

| Enum | Number means | Who establishes the numbering scope? |
| --- | --- | --- |
| `KESTREL_MEMORY_LOCATOR_KIND_INVALID` | Not valid | No one; reject |
| `..._LINUX_NUMA_NODE` | Linux node ID (e.g. node 0, node 2) | The source's Linux system context; **no execution ID field** |
| `..._LINUX_CXL_REGION` | Linux CXL region number (e.g. `region0` → `0`) | The source's Linux system context; **no execution ID field** |
| `..._VULKAN_HEAP` | Vulkan memory heap index | **Explicit execution-observation ID** of the queried Vulkan device |
| `..._LEVEL_ZERO_LOCAL` | Level Zero local-memory enumeration ordinal | **Explicit execution-observation ID** of the queried Level Zero device |

**Zero is invalid for the *enum tag*, but `0` is a valid numeric NUMA node, CXL region number, Vulkan heap index and Level Zero ordinal.** Do not reject value zero merely because one-based builder IDs use zero as invalid.

Both enum families exist because PCI and DRM addresses aren't the same representation as memory-domain enumeration positions.

## 7. Five strongly typed temporary IDs

The pattern repeats five times:

```c
typedef struct {
    uint32_t value;
} kestrel_execution_observation_id_t;
```

Other names: `kestrel_discovery_source_id_t`, `kestrel_physical_observation_id_t`, `kestrel_memory_observation_id_t`, `kestrel_backend_observation_id_t`.

### Why not `typedef uint32_t`?

```c
typedef uint32_t physical_id_t;
typedef uint32_t execution_id_t;
```

Those are both aliases of the **same C type**, so accidentally swapping one with the other is not caught by the type system. Distinct struct types are **not implicitly interchangeable**, which catches whole categories of bugs at compile time.

### What an ID actually means

- `value == 0` means **invalid/unassigned**.
- Positive values are **one-based indices/handles** into a builder-local record category, not pointers and not OS device numbers.
- IDs are **temporary** and only meaningful within the builder that issued them.
- The ID namespaces are independent: `physical { .value = 1 }` and `memory { .value = 1 }` are different IDs and can legitimately coexist.
- The actual registered record should also retain its **source ID**, because an ID alone does not express the reporting provenance.
- Caller-supplied IDs passed to subsequent registration operations must have been issued by the current live builder, for the appropriate category.

The header's strong types prevent accidental cross-**category** interchange, but they do **not** prove at compile time that a given ID belongs to the current builder or is a currently valid record. That is a **runtime validation obligation**. A forged or stale `.value` is still representable in C.

### Why separate temporary IDs from canonical IDs?

`kestrel_topology.h` also declares types such as `kestrel_physical_device_id_t`, `kestrel_execution_target_id_t`, `kestrel_memory_space_id_t` and `kestrel_backend_instance_id_t`. Those refer to the **later canonical runtime topology**, not the Slice 2 observation ledger. Do not silently convert one into the other just because each contains a `uint32_t`.

## 8. Physical PCI and Linux DRM locators

### `kestrel_pci_bdf_locator_t`

```c
typedef struct {
    uint32_t domain;
    uint8_t bus;
    uint8_t device;
    uint8_t function;
} kestrel_pci_bdf_locator_t;
```

**BDF** = **B**us, **D**evice, **F**unction, with a PCI domain/segment included. Example `0000:01:00.0`: domain 0, bus 1, device 0, function 0. This is an *address in the current PCI topology*, not a vendor UUID. It can change if hardware placement, firmware configuration or system topology changes. It also does not decide whether two **API execution targets** are the same logical target.

Typical ordinary PCI bounds that an adapter/validator should respect: device number **0–31**, function number **0–7** in conventional PCI function numbering; bus is represented with 8 bits; domain is stored as 32 bits here. Those bounds are validation policy, not encoded by the C field widths alone.

### `kestrel_drm_locator_t`

```c
typedef struct {
    kestrel_drm_node_kind_t node_kind;
    uint32_t major;
    uint32_t minor;
} kestrel_drm_locator_t;
```

This describes a DRM primary or render node by **Linux character-device numbers**. `node_kind` disambiguates the node class. Major/minor are not the same thing as a path string; they provide structured evidence that can be compared in the correct Linux context. A DRM node locates a kernel-visible endpoint, not a universal silicon identity.

### `kestrel_locator_value_t`

```c
typedef struct {
    kestrel_locator_kind_t kind;
    union {
        kestrel_drm_locator_t drm_locator;
        kestrel_pci_bdf_locator_t pci_bdf_locator;
    } address;
} kestrel_locator_value_t;
```

This is a **tagged union**. `kind` is the tag/discriminator. `address` is a union: the alternatives occupy overlapping storage, large enough and aligned for the largest member. **Exactly one interpretation is selected by `kind`.**

```text
kind = PCI_BDF          => read address.pci_bdf_locator
kind = LINUX_DRM_DEVICE => read address.drm_locator
kind = INVALID          => reject; do not interpret address
```

Why? Because without the tag, identical bytes could be misread as different representations. A builder should validate the tag, use only the selected member and **never `memcmp` an entire union/padded struct as an identity key**. Unselected union bytes and padding do not contain a second valid locator claim.

## 9. Memory locators and their scope

This is **A09's most easily forgotten idea**. Re-read this section whenever `scope_execution_id` feels redundant.

### `kestrel_device_scoped_memory_locator_t`

```c
typedef struct {
    kestrel_execution_observation_id_t scope_execution_id;
    uint32_t index;
} kestrel_device_scoped_memory_locator_t;
```

`scope_execution_id` = **the execution observation for the API device whose memory enumeration was queried**.  
`index` = **the position/ordinal assigned by that API within *that device's* enumeration**.

The `index` is **not**:

- An address in memory.
- The ID of a Kestrel memory observation.
- A global Vulkan or Level Zero heap ID.
- A pointer or offset into the builder's internal arrays.

For Vulkan, index 0 means heap 0 of that particular `VkPhysicalDevice`'s reported memory properties. For Level Zero, ordinal 0 refers to entry 0 from a particular device's `zeDeviceGetMemoryProperties` enumeration.

**The same index can validly occur on two different execution observations:**

```text
(VULKAN_HEAP, scope = E1, index = 0)   !=   (VULKAN_HEAP, scope = E2, index = 0)
```

Nor should `(VULKAN_HEAP, E1, 0)` be equated with `(LEVEL_ZERO_LOCAL, E1, 0)`: the **kind** also defines the numbering system.

### `kestrel_memory_locator_value_t`

```c
typedef struct {
    kestrel_memory_locator_kind_t kind;
    union {
        uint32_t linux_numa_node_id;
        uint32_t linux_cxl_region_id;
        kestrel_device_scoped_memory_locator_t device_scoped;
    } address;
} kestrel_memory_locator_value_t;
```

This is **kind + appropriate address representation**:

```text
LINUX_NUMA_NODE   -> address.linux_numa_node_id
LINUX_CXL_REGION  -> address.linux_cxl_region_id
VULKAN_HEAP       -> address.device_scoped.{scope_execution_id,index}
LEVEL_ZERO_LOCAL  -> address.device_scoped.{scope_execution_id,index}
```

### Why Linux NUMA and CXL have no execution scope

Linux NUMA node numbers and CXL region numbers are interpreted in a **Linux system/reporting-source context**. They are not numbered separately for each Vulkan/Level Zero execution device. Thus no `scope_execution_id` is needed for those kinds.

The *C union* is always sized for its largest alternative. That does **not** mean a NUMA/CXL locator logically has an execution scope; the inactive `device_scoped` member is simply not used.

### Why `EXECUTION_MEMORY` cannot substitute for the scope

Consider a memory observation M1 associated with **both** E1 and E2:

```text
EXECUTION_MEMORY(E1, M1)
EXECUTION_MEMORY(E2, M1)
```

If M1 receives locator `VULKAN_HEAP(index=0)` *without a scope*, which API device's heap 0 did the reporter enumerate? The associations do not answer that. The locator therefore carries its **own explicit enumeration scope**.

- **`observation_owner`** in `register_memory_locator`: the memory observation *receiving* this evidence.
- **`scope_execution_id`** inside its Vulkan/Level Zero value: the API device whose local numbering makes `index` meaningful.

Those roles are distinct even when the owner M1 is associated with scope E1.

### Source and scope consistency

For A09, a Vulkan memory-heap locator must be reported through the Vulkan source, with a scope that identifies an existing Vulkan-source execution observation. A Level Zero local-memory locator follows the analogous Level Zero rule. Linux NUMA/CXL locators must be reported through the compatible Linux discovery source. Memory owner, scope execution (where applicable), and reporter must belong to the **same registered source**. Cross-source evidence is stored separately and correlated later.

Source-specific enumeration validity (e.g. index less than the count returned by the API) is principally established by the **discovery adapter**. The builder cannot know an enumeration's size merely from this header and must not fabricate one.

## 10. Five observation descriptors

Descriptors are **caller-supplied input values**. They contain data about a source or observation, **not the observation's builder-assigned ID**. An output ID is delivered separately on successful registration.

In this header, descriptors contain only fixed-size fields and inline structs: simple owned value copying can suffice. The word *deep copy* here means **the builder does not retain caller-owned descriptor pointers**; it does not imply a particular allocator or dynamic string duplication.

### 10.1 `kestrel_source_descriptor_t`

```c
typedef struct {
    kestrel_discovery_source_kind_t kind;
} kestrel_source_descriptor_t;
```

Records the reporting mechanism. Example: Vulkan. The caller registers the source **before** registering any of that source's observations. Approved policy: at most one active registered source **per kind per builder**. One registered Vulkan source can report multiple Vulkan devices.

### 10.2 `kestrel_physical_observation_descriptor_t`

```c
typedef struct {
    kestrel_compute_class_t compute_class;
    char name[KESTREL_MAX_TOPOLOGY_NAME];
    char vendor[KESTREL_MAX_VENDOR_NAME];
    kestrel_gpu_integration_t gpu_integration;
} kestrel_physical_observation_descriptor_t;
```

| Field | Meaning |
| --- | --- |
| `compute_class` | CPU, GPU, accelerator, unknown, etc. as defined in the common header |
| `name` | Source-reported display name, inline char array |
| `vendor` | Source-reported vendor, inline char array |
| `gpu_integration` | Whether a **GPU** is reported integrated, non-integrated or unknown |

`gpu_integration` does not say which memory heap a device uses, whether that heap is shared, or whether device-local memory implies dedicated VRAM. **For non-GPU observations use the approved `UNKNOWN` integration state; reject `INVALID`.** For GPU observations, unknown is still allowed when the source cannot establish the classification.

### 10.3 `kestrel_execution_observation_descriptor_t`

```c
typedef struct {
    kestrel_compute_class_t compute_class;
    char name[KESTREL_MAX_TOPOLOGY_NAME];
    kestrel_gpu_integration_t gpu_integration;
} kestrel_execution_observation_descriptor_t;
```

Describes a **compute surface exposed by an interface**: for example, a CUDA target or Vulkan device. A physical GPU may have multiple execution observations if different APIs report it; this is expected. The descriptor does not include a vendor, because that field is not in this type, and it does **not** identify a physical backing device by itself. Add a `BACKED_BY` relationship only when the **same source** can legitimately report that link.

### 10.4 `kestrel_memory_observation_descriptor_t`

```c
typedef struct {
    kestrel_memory_kind_t kind;
    char name[KESTREL_MAX_TOPOLOGY_NAME];
    bool capacity_known;
    uint64_t capacity_bytes;
} kestrel_memory_observation_descriptor_t;
```

This describes a **reported memory domain/space**, not a separate guaranteed physical RAM module.

- `kind`: `SYSTEM`, `DEVICE_LOCAL`, `UNKNOWN` (and `INVALID` as a sentinel, in the common header).
- `name`: source-provided label.
- `capacity_known`: whether the source reported an actual capacity.
- `capacity_bytes`: byte count **only when capacity is known**; approved Slice 2 validation requires this to be **zero if `capacity_known == false`**.

`DEVICE_LOCAL` does **not** necessarily mean standalone VRAM: integrated GPUs and API-defined heaps can make naive interpretations misleading. Nor is `capacity_bytes` the amount currently free/allocatable. **Never simply sum all memory observation capacities**: overlapping reports can describe the same physical backing storage.

### 10.5 `kestrel_backend_observation_descriptor_t`

```c
typedef struct {
    kestrel_backend_family_t family;
    kestrel_execution_observation_id_t execution_observation_id;
} kestrel_backend_observation_descriptor_t;
```

A **backend-family claim** attached to a previously registered execution observation. Typical families in the common header include scalar, AVX2, Vulkan, CUDA and Level Zero. It is not a new physical device and not itself proof that the backend is fully initialized or operational. The referenced execution ID must be valid for the same reporting source.

### Descriptors are not registration history

Descriptors may be on the caller's stack, heap or elsewhere; they need only remain valid during the call. A successful registration copies the relevant **values** into builder-owned storage. The caller can reuse or overwrite the original after the function returns. Conversely, the builder must not save raw pointers to the caller's temporary descriptor.

## 11. Three locator descriptors

```c
typedef struct {
    kestrel_locator_value_t value;
} kestrel_physical_locator_descriptor_t;

typedef struct {
    kestrel_locator_value_t value;
} kestrel_execution_locator_descriptor_t;

typedef struct {
    kestrel_memory_locator_value_t value;
} kestrel_memory_locator_descriptor_t;
```

**Why three wrapper types if two hold the same `kestrel_locator_value_t`?**

They keep **owner categories explicit**. The first attaches a PCI/DRM locator to a *physical* observation, the second to an *execution* observation. The third attaches one of the memory-specific locators to a *memory* observation.

This is intentional strong typing. A memory locator descriptor is **not** a generic `kestrel_locator_value_t`; it correctly wraps `kestrel_memory_locator_value_t` in the uploaded A09 header.

The wrappers make it harder to pass evidence to the wrong registration API. A descriptor does not contain the observation owner ID: that owner is supplied explicitly to the registration function.

## 12. Function signatures: pointers and ownership

All 14 registration functions return `kestrel_status_t`; they can fail and **must not silently corrupt ledger state**.

### The recurring signature pattern

```c
kestrel_status_t kestrel_topology_builder_register_...(
    kestrel_topology_builder_t *builder,
    kestrel_discovery_source_id_t reporting_source_id,
    const some_descriptor_t *input,
    some_observation_id_t *output_id);
```

- **`builder`**: pointer to the mutable opaque builder instance.
- **`reporting_source_id`**: value of a registered source ID; this is **provenance and ownership validation context**, not a security authorization token.
- **`const ... *input`**: registration reads the caller's descriptor/identity; the function contract is to not modify the supplied data through that pointer. `const` on this parameter does not enforce total immutability elsewhere.
- **`... *output_id`**: caller-owned writable location where the newly assigned temporary ID is written **on success**. It appears only for registration functions that *create* a source/observation record.

**Why do identities, locators and relationships not return fresh IDs?** Because they *attach claims to existing observations* rather than create a new source/physical/execution/memory/backend observation. Their evidence records still occupy private builder storage; their API does not currently expose independent evidence-record handles.

### The `const` nuance

`const descriptor_t *` makes the descriptor read-only *through that pointer*, not a mandatory heap copy operation or a magic concurrency guarantee. The builder must copy data before return, and caller mutation must not change saved observations.

## 13. All 14 registration functions, individually

This is the complete public registration operation inventory. The exact names and arguments matter; treat this as an API map.

### 1. `kestrel_topology_builder_register_source`

```c
register_source(builder, const source_descriptor*, source_id*);
```

**Creates** a registered reporting source such as Vulkan. The output is a new `kestrel_discovery_source_id_t`. No source ID input exists because this operation **creates the source itself**. Reject invalid/duplicate source kinds according to the approved contract. Register a source before any resource/evidence registrations associated with it.

### 2. `kestrel_topology_builder_register_physical_observation`

```c
register_physical_observation(builder, reporting_source_id,
                              const physical_descriptor*, physical_observation_id*);
```

**Creates** a source-owned physical device observation. Data include compute class, name, vendor and GPU integration. Returns a temporary physical observation ID. It does not prove equivalence to physical observations reported by other sources.

### 3. `kestrel_topology_builder_register_execution_observation`

```c
register_execution_observation(builder, reporting_source_id,
                               const execution_descriptor*, execution_observation_id*);
```

**Creates** a source-owned execution observation. This is the record referenced later by backend observations, backing/subtarget relations, memory relations, and GPU memory enumeration scopes.

### 4. `kestrel_topology_builder_register_memory_observation`

```c
register_memory_observation(builder, reporting_source_id,
                            const memory_descriptor*, memory_observation_id*);
```

**Creates** a source-owned memory-space observation. This operation is separate from registering an execution device because a single execution target may be associated with multiple memory domains, and multiple execution targets may be associated with a shared/overlapping domain. `capacity_known` and `capacity_bytes` must remain coherent.

### 5. `kestrel_topology_builder_register_backend_observation`

```c
register_backend_observation(builder, reporting_source_id,
                             const backend_descriptor*, backend_observation_id*);
```

**Creates** a backend-family observation referring to an **existing** execution observation. Do not confuse its family with the discovery source enum or interpret its mere presence as ready-to-dispatch executable support.

### 6. `kestrel_topology_builder_register_physical_identity`

```c
register_physical_identity(builder, reporting_source_id,
                           physical_observation_id, const identity_value*);
```

**Attaches identity evidence** to an existing physical observation owned by that source. A physical NVIDIA GPU UUID is the illustrative identity kind. The function returns status, **not another physical ID**.

### 7. `kestrel_topology_builder_register_execution_identity`

```c
register_execution_identity(builder, reporting_source_id,
                            execution_observation_id, const identity_value*);
```

**Attaches identity evidence** such as CUDA, Vulkan, Level Zero or NVIDIA MIG device identity to an existing execution observation. The kind must be valid for that owner category. The identity is an external claim, not a builder-local primary key.

### 8. `kestrel_topology_builder_register_memory_identity` (A09)

```c
register_memory_identity(builder, reporting_source_id,
                         memory_observation_id, const identity_value*);
```

**Attaches memory identity evidence** to an existing memory observation. A09's two memory identity kinds are:

- `KESTREL_IDENTITY_KIND_NVDIMM_NAMESPACE_UUID` — identity of a logical NVDIMM namespace.
- `KESTREL_IDENTITY_KIND_CXL_PERSISTENT_REGION_UUID` — identity of a persistent CXL region.

Both use 16-byte UUID values in the approved design. **Not every memory space has an identity**; Vulkan heap index 0, for example, is a locator, not a UUID. Do not require a memory identity for every memory observation.

> **Cross-file dependency:** These two identity enum members live in **`kestrel_topology.h`**, not in this builder header. The supplied builder header can correctly declare this function while the common header still needs to be updated; verify it before compiling an A09 implementation.

### 9. `kestrel_topology_builder_register_backing`

```c
register_backing(builder, reporting_source_id,
                 execution_observation_id, physical_observation_id);
```

**Adds `BACKED_BY` evidence**: the source says execution target E has physical backing P. Both endpoints must be registered observations of the **same source**. This does not merge E and P (they are different resource categories) and does not claim exclusive access to P.

### 10. `kestrel_topology_builder_register_subtarget`

```c
register_subtarget(builder, reporting_source_id,
                   child_execution_observation_id, parent_execution_observation_id);
```

**Adds `SUBTARGET_OF` evidence**: a child execution target is a reported subtarget of another execution target. Example: a Level Zero subdevice of a Level Zero root device. Both must be same-source execution observations. This is an observed hierarchy relation; do not silently conclude that the entire mixed relation graph is acyclic or that all potential bad graph structures are handled without additional validation.

### 11. `kestrel_topology_builder_register_execution_memory`

```c
register_execution_memory(builder, reporting_source_id,
                          execution_observation_id, memory_observation_id);
```

**Adds `EXECUTION_MEMORY` evidence**: source associates a compute execution target with a memory domain. It does **not** itself prove allocation rights, read/write accessibility, exclusivity, NUMA proximity, coherence, bandwidth, or non-overlapping physical bytes. Both observations must be from the same source.

### 12. `kestrel_topology_builder_register_physical_locator`

```c
register_physical_locator(builder, reporting_source_id,
                          physical_observation_id, const physical_locator_descriptor*);
```

**Attaches PCI BDF or Linux DRM locator evidence** to a physical observation. It does not change the physical observation's temporary ID or convert the address into a unique identity.

### 13. `kestrel_topology_builder_register_execution_locator`

```c
register_execution_locator(builder, reporting_source_id,
                           execution_observation_id, const execution_locator_descriptor*);
```

**Attaches PCI BDF or Linux DRM locator evidence** to an execution observation. Two API execution observations might legitimately report the same PCI BDF because they point back to the same underlying PCI function; do not merge their execution IDs in the builder.

### 14. `kestrel_topology_builder_register_memory_locator` (A09)

```c
register_memory_locator(builder, reporting_source_id,
                        memory_observation_id, const memory_locator_descriptor*);
```

**Attaches memory locator evidence** to a memory observation. The locator kind selects Linux NUMA ID, Linux CXL region ID, Vulkan `(execution scope, heap index)` or Level Zero `(execution scope, memory ordinal)`. The scope is necessary only for the last two. The source must be consistent with the locator kind, and any explicit scoped execution observation must be valid and source-owned.

### Inventory by category

| Category | Number | Registration operations |
| --- | ---: | --- |
| Source | 1 | source |
| Observations | 4 | physical, execution, memory, backend |
| Identity evidence | 3 | physical, execution, memory |
| Relations | 3 | backing, subtarget, execution-memory |
| Locator evidence | 3 | physical, execution, memory |
| **Total** | **14** | **14 independent registration categories** |

## 14. The three structural relationships

### `BACKED_BY(E1, P1)`

```text
Execution E1  ----backed by---->  Physical P1
```

This connects an API-visible compute target to the physical hardware that the source says underlies it. It preserves the distinction between the two resource types.

### `SUBTARGET_OF(E2, E1)`

```text
Execution E2 (child)  ----subtarget of---->  Execution E1 (parent)
```

This captures a reported hierarchy: e.g. a Level Zero subdevice. A child/parent relation is not an independent physical identity claim. **Cycles, self-parenting, duplicate edges and source consistency are separate validation concerns**; do not rely on the header's current “DAG” wording as a proof.

### `EXECUTION_MEMORY(E1, M1)`

```text
Execution E1  ----associated with---->  Memory M1
```

An association is **weaker than an accessibility contract**. It is a source-specific report that the entities relate within that interface's view. It does not mean E1 owns M1, can allocate from every byte in M1 or has exclusive use of it.

Because memory is a first-class observation, you can represent both one-to-many and many-to-one patterns without embedding memory inside every compute device struct.

## 15. A worked two-GPU example

Suppose one Vulkan discovery source reports two GPU execution observations:

```text
Source S1 = VULKAN

Execution E1 = Vulkan GPU A
Execution E2 = Vulkan GPU B

Memory M1 = heap 0 reported for E1
Memory M2 = heap 0 reported for E2

Locator for M1: (VULKAN_HEAP, scope=E1, index=0)
Locator for M2: (VULKAN_HEAP, scope=E2, index=0)

Relation E1 -> M1
Relation E2 -> M2
```

**Both heap numbers are zero; that is not a collision.** Their explicit execution scopes distinguish them. The memory observation IDs M1 and M2 are builder-generated handles; the API's heap indices are separate external locator values.

The reported heap capacities could be equal; that still would not justify deduplicating these memory observations without further evidence. Likewise, separate Vulkan executions are not automatically two separate physical GPUs if the API were to expose multiple targets for shared underlying hardware.

## 16. A worked shared-memory example

Imagine a host CPU and an integrated GPU reporting memory associations within a source's permitted observation scope:

```text
Execution E1 = CPU execution target
Execution E2 = integrated GPU execution target
Memory M1    = reported system-memory domain

EXECUTION_MEMORY(E1, M1)
EXECUTION_MEMORY(E2, M1)
```

This is **conceptually valid as a representation** *when a single reporting source actually establishes these same-source facts*. Do **not** fabricate cross-source associations between HOST_CPU and VULKAN records: Slice 2's registration contracts require source-owned endpoints; cross-source reconciliation comes later.

Why not embed M1 inside E1 and another copy inside E2? Because that can misrepresent shared memory as two independently countable capacities. Instead, the graph can express association without claiming a second physical memory pool.

`gpu_integration == INTEGRATED` is **classification evidence**, not proof that a particular memory observation is physically shared, cache coherent, or CPU-accessible.

## 17. A worked memory locator example

The following is **illustrative descriptor construction** (not a complete discovery implementation):

```c
kestrel_memory_locator_descriptor_t vulkan_heap = {0};
vulkan_heap.value.kind = KESTREL_MEMORY_LOCATOR_KIND_VULKAN_HEAP;
vulkan_heap.value.address.device_scoped.scope_execution_id = E1;
vulkan_heap.value.address.device_scoped.index = 0;

/* Add this locator to existing memory observation M1. */
/* register_memory_locator(builder, S1, M1, &vulkan_heap); */
```

For a Linux NUMA node:

```c
kestrel_memory_locator_descriptor_t numa = {0};
numa.value.kind = KESTREL_MEMORY_LOCATOR_KIND_LINUX_NUMA_NODE;
numa.value.address.linux_numa_node_id = 2;

/* No execution scope exists in the active NUMA union alternative. */
```

For a Linux CXL region:

```c
kestrel_memory_locator_descriptor_t cxl = {0};
cxl.value.kind = KESTREL_MEMORY_LOCATOR_KIND_LINUX_CXL_REGION;
cxl.value.address.linux_cxl_region_id = 0; /* Valid region number. */
```

For Level Zero, use `.value.kind = KESTREL_MEMORY_LOCATOR_KIND_LEVEL_ZERO_LOCAL`, then set `.address.device_scoped.scope_execution_id` to the queried Level Zero execution observation and `.index` to its device-local memory ordinal.

These examples reinforce two rules:

1. The enum `kind` selects the **active union member**.
2. The **reporting source and owner** are passed to the API and are **not** the same thing as the optional execution enumeration scope.

## 18. Identity and locator validation rules

This table describes the **approved A09/Slice 2 intended validation policy**, not behavior proven by a header declaration.

| Registration | Validate | Do not do |
| --- | --- | --- |
| Any | Non-null builder; valid IDs, tags and descriptors; builder in legal state | Accept invented/stale IDs |
| Source | Source kind known and nonzero; kind not already registered | Treat source as device identity |
| Physical identity | Owner exists and belongs to source; physical-compatible identity kind; valid length/bytes | Attach execution or memory UUID kinds to physical owners |
| Execution identity | Same-source execution owner; execution-compatible identity kind; kind-specific format | Infer physical equivalence just from UUID kind |
| Memory identity | Same-source memory owner; only NVDIMM namespace / persistent CXL region UUID kinds; exactly 16 bytes, not all zero | Demand UUID for ordinary system RAM or Vulkan heaps |
| Physical/execution locator | Same-source owner; valid `PCI_BDF`/DRM kind and selected fields | Compare inactive union bytes or infer physical identity |
| Linux NUMA locator | Memory owner exists and same source; compatible Linux reporting source; valid numeric node ID | Require execution scope or reject numeric ID zero |
| Linux CXL locator | Memory owner/source valid; compatible Linux reporting source; valid region number | Pretend `region0` is a globally unique UUID |
| Vulkan heap locator | Same-source memory owner, correct Vulkan source; `scope_execution_id` exists and belongs to that Vulkan source | Treat heap index 0 on different devices as the same resource |
| Level Zero local locator | Analogous Level Zero source and same-source execution scope | Treat memory ordinal as a universal ID |
| Relations | Both/all endpoint IDs exist and match reporting source | Manufacture cross-source relations at registration time |

Identity formats are **kind-specific**. The shared `kestrel_identity_value_t` has a maximum 64-byte array, but that maximum does **not** mean every identity kind can be 64 bytes. The A09 memory UUID kinds use 16 bytes. Other UUID/MIG normalization rules belong to the source-specific validation contract. A UUID isn't automatically an authenticated hardware attestation: it is evidence reported through a discovery mechanism.

## 19. What the private builder must eventually store

The header only exposes an opaque `kestrel_topology_builder_t`; its internal arrays belong in implementation `.c` code. The approved A09 ledger design uses **14 independently growing, typed private record arrays**:

| # | Private record category | Its essential contents |
| ---: | --- | --- |
| 1 | Registered sources | Source descriptor/kind |
| 2 | Physical observations | Source ID + physical descriptor |
| 3 | Execution observations | Source ID + execution descriptor |
| 4 | Memory observations | Source ID + memory descriptor |
| 5 | Backend observations | Source ID + backend descriptor/reference |
| 6 | Physical identity evidence | Source ID + physical owner ID + identity value |
| 7 | Execution identity evidence | Source ID + execution owner ID + identity value |
| 8 | Memory identity evidence | Source ID + memory owner ID + identity value |
| 9 | Physical locator evidence | Source ID + physical owner ID + locator |
| 10 | Execution locator evidence | Source ID + execution owner ID + locator |
| 11 | Memory locator evidence | Source ID + memory owner ID + memory locator |
| 12 | Backing relations | Source ID + execution ID + physical ID |
| 13 | Subtarget relations | Source ID + child execution ID + parent execution ID |
| 14 | Execution-memory relations | Source ID + execution ID + memory ID |

These are **conceptual private record fields**. The public header does not mandate a particular private C struct layout, field order, or allocation function. Keeping the arrays separate maintains typed ownership and reduces ambiguity.

### Why fourteen arrays rather than one giant struct per GPU?

Not every observation has every kind of evidence or connection. A memory observation could have multiple locators; an execution observation could relate to multiple memory observations. Separate arrays make it possible to append independently while retaining the original source and ownership category.

### Growth policy previously approved for Slice 2

- **Independent dynamically growing arrays**, each with initial capacity **4** when first allocated.
- When growth is required, use **doubling** if sufficient; otherwise use the required size plus approximately **25% headroom**, with arithmetic overflow/limit checks.
- **One allocation attempt per array growth**; deterministic allocation-failure testing must be possible.
- A successful record append consumes one slot (and possibly one new one-based ID for the five source/observation categories).
- On failure, no new logical record appears and **no observation ID is consumed**; prior records remain valid. Physical buffer capacity may nevertheless have grown during preparation.

This is **design context** for implementing the builder, not executable behavior present in the header today. The design did **not** require the arrays to be managed by an arena; ordinary independently growable arrays are appropriate.

## 20. Error handling and atomic registration

The shared core header defines `kestrel_status_t` and the status codes:

| Code | Meaning | Representative situation |
| --- | --- | --- |
| `KESTREL_STATUS_SUCCESS` | Registration completed | New record committed |
| `KESTREL_STATUS_INVALID_ARGUMENT` | Caller supplied an invalid argument/value | Null descriptor, invalid enum, bad UUID length |
| `KESTREL_STATUS_INVALID_STATE` | Operation cannot proceed in the current state | Invalid lifecycle or duplicate source where prohibited |
| `KESTREL_STATUS_OUT_OF_MEMORY` | Required memory allocation failed | Growing an evidence array fails |
| `KESTREL_STATUS_LIMIT_EXCEEDED` | A representational/count/size limit would be breached | One-based `uint32_t` handle space or capacity arithmetic overflow |

The **transactional property** is important:

```text
validate inputs and owner/source membership
         -> prepare any capacity
         -> copy record values
         -> commit record count + new ID only upon success
```

If registration fails after validation or allocation preparation, **the observable logical ledger must remain unchanged**. No half-inserted evidence, no dangling owner reference, no skipped one-based ID. If output IDs are intended to be success-only, do not overwrite the caller's output argument on failure.

Keep the difference clear: **allocator capacity may increase** even though no logical record has been committed. Atomicity here is about the *published ledger state*, not about rolling back every reserved byte.

## 21. Lifecycle, concurrency and boundaries

The opaque type is declared in the common header:

```c
typedef struct kestrel_topology_builder kestrel_topology_builder_t;
```

The common header also declares `kestrel_topology_builder_create(...)`, `kestrel_topology_builder_destroy(...)` and `kestrel_runtime_topology_destroy(...)`. This builder header supplies the **registration surface** after creation.

Approved lifecycle design for Slice 2:

- **At most one live topology builder per process.** Builder creation atomically reserves that right using C11 atomics; destruction releases it, and an out-of-memory creation path must release a reservation it made.
- The builder owns all successful registrations and their copied values until destruction (or an explicit later topology transfer stage, if designed).
- Registration is **not promised thread-safe**. A single-live-builder rule does **not** mean multiple threads may concurrently call registration on that builder.
- Builder observation IDs become invalid after the builder is destroyed. They are **not** stable persistent machine IDs.
- The canonical runtime topology is a **different object** and a **different stage**. The header alone neither builds nor reconciles that topology.

**State of implementation matters:** The public contract can be fully designed while the `.c` storage and validation remain incomplete. Review the current implementation and tests before assuming the lifecycle rule or any registration function actually executes.

## 22. Comments in the header that need careful interpretation

The uploaded code contains several comments that communicate the intended direction but use stronger wording than the interface guarantees. **This guide does not silently change your header.** It records safer interpretations for future implementation and an optional later comment cleanup.

| Header wording (paraphrased) | What to remember |
| --- | --- |
| “Append-only, objective ledger of hardware claims” | Better thought of as an **append-only ledger of source-reported evidence**; sources can be wrong or incomplete. “Objective” describes preserving claims, not their truth. |
| “Foreign keys referencing internal builder arenas” | IDs reference builder-owned *records*; the implementation does not have to use an **arena allocator**. |
| “Descriptors … allocated on caller's stack” | Descriptors can reside in **any valid caller storage**, not only the stack. |
| “Deep copy … into an arena or pool allocator” | Here all fields are inline; value copy suffices. **Allocator choice is not specified by this header.** |
| “`const` … guarantee caller payload is read-only” | `const` prevents modification *through that pointer*, but does not make mutable input globally immutable or a call thread-safe. |
| “Source ID acts as an authorization context” | It is a **provenance/ownership validation context**, not a credential or security boundary. |
| “Relationships construct a DAG” | The API describes a **directed relation graph**. Acyclicity requires explicit validation/contract; don't assert global DAG status merely from the declarations. |
| “EXECUTION_MEMORY means an API pathway to address the block” | Narrower intended rule: it records an **association**. Do not infer allocation permission or guaranteed accessibility. |
| “Inactive union member causes undefined behavior” | The important rule is to respect the **tag** and interpret only the selected member; exact C union aliasing rules are subtler than a blanket statement about all reads. |
| “Fatal compiler error” for wrong ID category | Different struct types make direct argument interchange a **constraint violation requiring a diagnostic**. The exact compiler message/fatality depends on compiler/settings. |

**Optional documentation cleanup later:** rename “DEVICE LOCATOR EVIDENCE REGISTRATION” to a broader evidence section or move the two memory functions under a separate A09 heading; clarify the DAG, allocator and association comments. **None of these comment fixes is required to understand the already declared C types.**

## 23. Where A07, A08 and A09 fit

| Amendment | What changed | Relevant declarations in this header |
| --- | --- | --- |
| **A07 — Level Zero** | Accept Level Zero as a discovery source and execution backend family; model root/subdevices generically | `KESTREL_DISCOVERY_SOURCE_LEVEL_ZERO`; `SUBTARGET_OF`; backend family comes from common header |
| **A08 — GPU integration** | Record whether GPU is reported integrated/non-integrated/unknown on **physical and execution observations** | `gpu_integration` in both descriptors; enum defined in common header |
| **A09 — Memory identities and locators** | Add evidence for NVDIMM/CXL memory UUIDs and scoped/unscoped memory locations | Memory locator enum, `kestrel_device_scoped_memory_locator_t`, memory union/descriptor, `register_memory_identity`, `register_memory_locator` |

A09 **does not require** a new category of observation, a new memory ID type or a new relationship kind. It adds **two evidence categories** (the thirteenth and fourteenth private arrays) and two functions to the twelve existing registration categories. The NVDIMM/CXL UUID enum additions belong in the **common** `kestrel_topology.h`.

For future TPU/NPU support, the existing `KESTREL_COMPUTE_CLASS_ACCELERATOR` can represent the general hardware class. This header does not need TPU/NPU-specific resource types merely to preserve source observations. Concrete discovery/runtime adapters would be later work.

## 24. What not to infer from topology observations

A good six-month review is to ask what the builder **cannot truthfully claim**:

- A matching name, capacity, UUID-like byte string or PCI locator **does not automatically justify merging** independent source observations.
- A `DEVICE_LOCAL` memory kind does **not** guarantee separate VRAM.
- An `INTEGRATED` GPU classification does **not** prove any particular memory-sharing, coherence or bandwidth property.
- Two memory observations with equal reported capacities are **not** automatically the same region; nor are they automatically disjoint regions.
- A `BACKED_BY` relation does **not** make physical and execution observations interchangeable.
- A `SUBTARGET_OF` relation does **not** assign a new physical device to the child.
- An `EXECUTION_MEMORY` relation does **not** grant allocation or access permission.
- A Vulkan heap `index` or Level Zero ordinal is **not** a durable resource identity or address.
- A source-reported identity is **evidence**, not independent proof that the source is correct.
- A successful registration **does not** mean any execution backend is initialized or capable of running kernels.
- The builder **does not** perform hardware discovery, cross-source reconciliation, performance measurement, scheduling or graph execution.

The general safety rule: **Store what is known; keep provenance; do not infer more than the evidence supports.**

## 25. Implementation and test checklist

Use this as a roadmap when resuming KES-004 Slice 2. **The list describes work to verify or perform, not work guaranteed completed.**

### Public header consistency

- [ ] `kestrel_topology.h` defines `kestrel_gpu_integration_t` and the two A09 memory UUID identity kinds.
- [ ] The builder header's `kestrel_memory_locator_descriptor_t` wraps `kestrel_memory_locator_value_t` (it does in this supplied snapshot).
- [ ] `KESTREL_MEMORY_LOCATOR_KIND_INVALID == 0` (it does in this snapshot).
- [ ] All 14 registration declarations match eventual `.c` definitions.
- [ ] Headers compile in isolation and together with representative callers.

### Lifecycle / storage

- [ ] C11 single-active-builder reservation and OOM cleanup.
- [ ] 14 typed independent arrays, with correct source ownership and no retained caller descriptor pointers.
- [ ] Overflow-safe capacity arithmetic, deterministic allocation failure behavior.
- [ ] Builder destruction frees all owned allocations and resets the caller's handle.

### Registration correctness

- [ ] Register each allowed source kind at most once; permit many observations per source.
- [ ] Validate enum tags, name termination, GPU integration rules, memory capacity-known rules.
- [ ] Validate five one-based ID namespaces and same-source ownership across evidence/relations.
- [ ] Validate identity kind owner compatibility, kind-specific byte lengths and all-zero rules.
- [ ] Validate selected PCI/DRM or memory-locator union alternatives.
- [ ] Validate correct Vulkan/Level Zero scope execution ID and reporting source kind.
- [ ] Accept numeric location index `0` where the API/OS numbering permits it.
- [ ] Register successfully without extra logical records, skipped IDs or partial writes on failure.

### Synthetic tests worth writing

| Test | What it catches |
| --- | --- |
| Vulkan E1 heap 0 vs Vulkan E2 heap 0 | Missing device scope / accidental deduplication |
| Level Zero subdevice and root | Incorrect hierarchy or source ownership |
| NUMA node 0 / CXL region 0 | Wrong zero-validation rule |
| Unsupported identity kind on memory | Cross-category identity acceptance |
| 16-byte UUID vs invalid length/all-zero | Incomplete identity validation |
| Same-memory observation associated with two executions | Accidental exclusive ownership assumption |
| Execution E from source S1, memory M from S2 | Cross-source relationship leakage |
| Scoped execution E from source S2 on memory M from S1 | Cross-source locator scope leakage |
| Forced OOM at each growth boundary | Partial logical registration / leaked or skipped IDs |
| Destroy and recreate builder | Single-live-builder reservation and cleanup |

**Implementation sequence:** finish/verify both public headers → lifecycle → common private storage/growth → source/observation registrations → identities/locators/relations → exhaustive validation/error tests → only then later discovery/reconciliation stages. Implementing memory-specific evidence does not eliminate the need for the shared builder storage foundation.

## 26. Six-month memory refresh

If you only have three minutes after reopening this project, read these statements:

1. **Slice 2 is a recorder, not a judge:** it captures source-specific observations and evidence without cross-source reconciliation.
2. **Five ID categories:** sources, physical, execution, memory, backends. All one-based, builder-local and strongly typed. They are *not* canonical topology IDs.
3. **Observation ≠ identity ≠ locator ≠ relationship.** A UUID, PCI address or heap index is evidence **about** a registered observation, not the observation's temporary ID.
4. **Memory is separate** because multiple executions can reference the same domain and one execution may expose many domains; overlapping reported capacities must not be summed blindly.
5. **Memory locator tag determines its payload:** Linux NUMA/CXL → one numeric ID; Vulkan/Level Zero → `scope_execution_id + index`.
6. **`index` is an API-local enumeration position**, not an address or Kestrel record ID. Two devices may both have `index = 0`.
7. **The locator owner and enumeration scope are different roles.** Owner receives evidence; scope tells you whose memory list defined the index.
8. **14 registration functions / 14 private record arrays:** 1 source + 4 observations + 3 identities + 3 relations + 3 locators.
9. **Within registration, relationships and evidence require consistent source ownership.** Cross-source matches happen later.
10. **Keep uncertainty explicit.** Don't invent physical identity, memory ownership, access permission or execution capability from weak evidence.

**A mnemonic:**

> **S**ource reported **O**bservation; **I**dentity says *which*; **L**ocator says *where/how numbered*; **R**elation says *connected to what*.  
> **S → O + I + L + R → later reconciliation.**

## 27. Glossary

| Term | Meaning in Kestrel |
| --- | --- |
| **Discovery source** | Mechanism that reports topology facts (Linux sysfs, CUDA, Vulkan, etc.) |
| **Observation** | Source-owned description of a physical, execution, memory or backend resource |
| **Physical observation** | Source's view of actual compute hardware |
| **Execution observation** | Source's API-visible compute interface/target |
| **Memory observation** | Source's reported memory domain/space |
| **Backend observation** | Backend-family association with a registered execution target |
| **Identity evidence** | Kinded bytes representing an external resource-identity claim |
| **Locator evidence** | Kinded external address/index used to locate or refer to a resource |
| **Provenance** | Which source reported the claim |
| **Scope** | Numbering context necessary to interpret a locator, e.g. the Vulkan device queried |
| **Ordinal/index** | Position in an API's enumeration, often beginning at 0 |
| **Tagged union** | `enum kind` + a C `union` whose active member depends on that kind |
| **Temporary builder ID** | One-based, typed handle valid only inside one live builder |
| **Canonical topology** | Later consolidated view produced after evaluating evidence |
| **Reconciliation** | Later process of correlating and evaluating source observations; not performed by Slice 2 |
| **Atomic logical registration** | On failure, records/IDs already visible stay unchanged and no new one is committed |

---

## Appendix: exact uploaded header

The following is the supplied `kestrel_topology_builder.h` snapshot, included **verbatim** so this reference remains auditable even if the header is edited later. **The preserved source comments are not all normative contracts**; see [Section 22](#22-comments-in-the-header-that-need-careful-interpretation).

**Source SHA-256:** `4e16b45bb1f7f6eed2efab91b3c6dc93299d51e66426e23ae603caaa8549bc03`  
**Snapshot line count:** 536

```c
#ifndef KESTREL_TOPOLOGY_BUILDER_H
#define KESTREL_TOPOLOGY_BUILDER_H

/*
 * KESTREL TOPOLOGY BUILDER
 *
 * This header defines the public interface for registering hardware
 * topology observations collected from different discovery sources.
 *
 * A discovery source might be Linux sysfs, CUDA, Vulkan, Level Zero,
 * or another mechanism that provides information about the machine.
 *
 * IMPORTANT ARCHITECTURE & PHILOSOPHY:
 * This builder acts strictly as an append-only, objective ledger of hardware
 * claims. In modern systems, the same physical silicon is often discovered
 * multiple times via different kernel subsystems (e.g., /sys/class/drm vs. lspci)
 * and user-space APIs (Vulkan, CUDA).
 *
 * If the builder attempted to merge these observations dynamically during discovery,
 * it would risk corrupting the topology with false positives. Therefore, it does NOT
 * attempt to reconcile observations from different sources or determine whether two
 * observations describe the same hardware. It assigns temporary, isolated uint32_t
 * primary keys to every claim.
 *
 * Deduplication and canonical graph generation are explicitly deferred to a separate
 * reconciliation phase that analyzes the complete ledger. The IDs declared here are
 * temporary, builder-local observation IDs, not canonical topology resource IDs.
 */

#include "kestrel_core.h"
#include "kestrel_topology.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>


/* ================================================================
 * 1. DISCOVERY AND LOCATOR TYPES
 * ================================================================ */

/*
 * Linux DRM exposes device nodes that can be used to identify
 * or interact with graphics devices.
 *
 * PRIMARY: A primary DRM device node, commonly /dev/dri/cardN.
 * RENDER:  A render node, commonly /dev/dri/renderDN.
 *
 * INVALID is the zero/uninitialized state.
 */
typedef enum
{
    KESTREL_DRM_NODE_KIND_INVALID = 0,
    KESTREL_DRM_NODE_KIND_PRIMARY,
    KESTREL_DRM_NODE_KIND_RENDER
} kestrel_drm_node_kind_t;


/*
 * Identifies the discovery mechanism reporting topology information.
 *
 * This is NOT the identity of a physical device.
 *
 * Example:
 * Linux sysfs and Vulkan might both report information about the
 * same GPU, but Kestrel treats them as separate discovery sources.
 *
 * LEVEL_ZERO represents discovery through Intel's Level Zero API.
 */
typedef enum
{
    KESTREL_DISCOVERY_SOURCE_INVALID = 0,
    KESTREL_DISCOVERY_SOURCE_HOST_CPU,
    KESTREL_DISCOVERY_SOURCE_LINUX_SYSFS,
    KESTREL_DISCOVERY_SOURCE_X86_CPUID,
    KESTREL_DISCOVERY_SOURCE_CUDA_DRIVER,
    KESTREL_DISCOVERY_SOURCE_VULKAN,
    KESTREL_DISCOVERY_SOURCE_NVIDIA_NVML,
    KESTREL_DISCOVERY_SOURCE_LEVEL_ZERO
} kestrel_discovery_source_kind_t;


/*
 * Describes the kind of location information reported for a device.
 *
 * A locator answers:
 * "Where or how is this resource addressed?"
 *
 * PCI_BDF:          PCI domain, bus, device, function address.
 * LINUX_DRM_DEVICE: Linux DRM device-node identifier.
 *
 * A locator is NOT a stable resource identity.
 * Multiple observations sharing a locator are not automatically merged.
 */

typedef enum
{
    KESTREL_LOCATOR_KIND_INVALID = 0,
    KESTREL_LOCATOR_KIND_PCI_BDF,
    KESTREL_LOCATOR_KIND_LINUX_DRM_DEVICE,
} kestrel_locator_kind_t;


typedef enum
{
    KESTREL_MEMORY_LOCATOR_KIND_INVALID = 0,
    KESTREL_MEMORY_LOCATOR_KIND_LINUX_NUMA_NODE,
    KESTREL_MEMORY_LOCATOR_KIND_LINUX_CXL_REGION,
    KESTREL_MEMORY_LOCATOR_KIND_VULKAN_HEAP,
    KESTREL_MEMORY_LOCATOR_KIND_LEVEL_ZERO_LOCAL,
} kestrel_memory_locator_kind_t;


/* ================================================================
 * 2. TEMPORARY BUILDER-LOCAL IDENTIFIERS
 * ================================================================ */

/*
 * Each ID type identifies a different category of builder record.
 *
 * IDENTIFIER STRONG TYPING:
 * In C, basic typedefs (e.g., typedef uint32_t id_a; typedef uint32_t id_b;)
 * are treated as identical types by the compiler, meaning they can be implicitly
 * cast and swapped without warnings.
 *
 * By wrapping the uint32_t inside a struct, the compiler treats each identifier
 * as a strictly distinct memory object. Passing a physical observation ID to a
 * function expecting an execution observation ID will trigger a fatal compiler error.
 *
 * These IDs act as foreign keys referencing internal builder arenas.
 * General rules:
 * - An ID value of 0 is invalid (universally treated as a null reference).
 * - Valid IDs are assigned during registration.
 * - IDs are local to the builder that created them.
 * - Different categories have independent ID namespaces.
 */

/* Identifies a registered discovery source. */
typedef struct
{
    uint32_t value;
} kestrel_discovery_source_id_t;


/* Identifies a physical-device observation reported by a source. */
typedef struct
{
    uint32_t value;
} kestrel_physical_observation_id_t;


/* Identifies an execution-target observation reported by a source. */
typedef struct
{
    uint32_t value;
} kestrel_execution_observation_id_t;


/* Identifies a memory-space observation reported by a source. */
typedef struct
{
    uint32_t value;
} kestrel_memory_observation_id_t;


/* Identifies a backend-instance observation reported by a source. */
typedef struct
{
    uint32_t value;
} kestrel_backend_observation_id_t;

typedef struct
{
    kestrel_execution_observation_id_t scope_execution_id;
    uint32_t index;
} kestrel_device_scoped_memory_locator_t;


/* ================================================================
 * 3. DEVICE LOCATOR REPRESENTATIONS
 * ================================================================ */

/*
 * Represents a PCI address in Domain:Bus:Device.Function form.
 *
 * Example:
 * 0000:01:00.0
 *
 * domain   = 0
 * bus      = 1
 * device   = 0
 * function = 0
 *
 * This describes a location in PCI topology, not necessarily a
 * unique or permanent hardware identity.
 */
typedef struct
{
    uint32_t domain;
    uint8_t bus;
    uint8_t device;
    uint8_t function;
} kestrel_pci_bdf_locator_t;


/*
 * Represents a Linux DRM device node using its device numbers.
 *
 * node_kind distinguishes primary nodes from render nodes.
 * major and minor identify the device node in the Linux device
 * numbering system.
 *
 * These are numeric device identifiers, not filesystem path strings.
 */
typedef struct
{
    kestrel_drm_node_kind_t node_kind;
    uint32_t major;
    uint32_t minor;
} kestrel_drm_locator_t;


/*
 * Generic device locator value.
 *
 * TAGGED UNION MEMORY MECHANICS:
 * This struct implements a Tagged Union (or Variant) memory layout. The union block
 * allocates only enough bytes to hold its largest member (either the DRM struct or
 * the PCI struct), ensuring minimal memory footprint.
 *
 * The 'kind' enum serves as the mandatory discriminator tag. When reading this struct,
 * the system must switch on the 'kind' tag to determine which internal memory offset
 * is safe to read.
 *
 * Attempting to read address.pci_bdf_locator when the tag is LINUX_DRM_DEVICE results
 * in undefined behavior by misinterpreting the DRM bytes as PCI coordinates.
 */
typedef struct
{
    kestrel_locator_kind_t kind;

    union
    {
        kestrel_drm_locator_t drm_locator;
        kestrel_pci_bdf_locator_t pci_bdf_locator;
    } address;
} kestrel_locator_value_t;


typedef struct
{
    kestrel_memory_locator_kind_t kind;

    union
    {
        uint32_t linux_numa_node_id;
        uint32_t linux_cxl_region_id;
        kestrel_device_scoped_memory_locator_t device_scoped;
    } address;

} kestrel_memory_locator_value_t;


/* ================================================================
 * 4. DISCOVERY OBSERVATION DESCRIPTORS
 * ================================================================ */

/*
 * DESCRIPTORS AS TRANSIENT PAYLOADS:
 * Descriptors are supplied by callers when registering observations. They act
 * exclusively as Data Transfer Objects (DTOs) and are transient payloads allocated
 * on the caller's stack.
 *
 * When passed into a registration function, the topology builder performs a deep copy
 * of the descriptor's fields into its own persistently managed internal memory
 * (e.g., an arena or pool allocator).
 *
 * Once the registration function returns, the caller is free to discard or overwrite
 * the descriptor. Because the ID assignment is handled internally by the builder
 * during this deep copy, descriptors themselves never contain observation IDs.
 */

/*
 * Describes a discovery source being registered with the builder.
 */
typedef struct
{
    kestrel_discovery_source_kind_t kind;
} kestrel_source_descriptor_t;


/*
 * Describes a reported PHYSICAL compute device.
 *
 * compute_class: CPU, GPU, accelerator, etc.
 * name:          Source-reported device name.
 * vendor:        Source-reported vendor.
 * gpu_integration: Whether the source reports the GPU as integrated,
 *                non-integrated, or cannot establish its classification.
 */
typedef struct
{
    kestrel_compute_class_t compute_class;
    char name[KESTREL_MAX_TOPOLOGY_NAME];
    char vendor[KESTREL_MAX_VENDOR_NAME];
    kestrel_gpu_integration_t gpu_integration;
} kestrel_physical_observation_descriptor_t;


/*
 * Describes a reported EXECUTION TARGET.
 *
 * An execution target represents a compute resource exposed for
 * execution through a particular interface (CUDA, Vulkan, Level Zero).
 */
typedef struct
{
    kestrel_compute_class_t compute_class;
    char name[KESTREL_MAX_TOPOLOGY_NAME];
    kestrel_gpu_integration_t gpu_integration;
} kestrel_execution_observation_descriptor_t;


/*
 * Describes a memory domain reported by a discovery source.
 *
 * IMPORTANT:
 * DEVICE_LOCAL does not automatically mean dedicated physical VRAM.
 * The descriptor also does not define allocation permissions,
 * available free memory, or memory accessibility.
 */
typedef struct
{
    kestrel_memory_kind_t kind;
    char name[KESTREL_MAX_TOPOLOGY_NAME];
    bool capacity_known;
    uint64_t capacity_bytes;
} kestrel_memory_observation_descriptor_t;


/*
 * Describes an execution backend associated with an existing
 * execution observation.
 */
typedef struct
{
    kestrel_backend_family_t family;
    kestrel_execution_observation_id_t execution_observation_id;
} kestrel_backend_observation_descriptor_t;


/* ================================================================
 * 5. LOCATOR EVIDENCE DESCRIPTORS
 * ================================================================ */

/* Locator evidence associated with a physical-device observation. */
typedef struct
{
    kestrel_locator_value_t value;
} kestrel_physical_locator_descriptor_t;


/* Locator evidence associated with an execution-target observation. */
typedef struct
{
    kestrel_locator_value_t value;
} kestrel_execution_locator_descriptor_t;

typedef struct
{
    kestrel_memory_locator_value_t value;
} kestrel_memory_locator_descriptor_t;


/* ================================================================
 * REGISTRATION API POINTER SEMANTICS (Sections 6, 7, 8)
 * ================================================================
 *
 * The registration API enforces strict state machine semantics through its
 * pointer qualifiers:
 *
 * 1. `kestrel_topology_builder_t *builder`: Passed as a mutable pointer because
 *    the internal ledger state and memory offset will be modified.
 * 2. `kestrel_discovery_source_id_t reporting_source_id`: Passed by value, acting
 *    as the mandatory authorization context for the insertion.
 * 3. `const kestrel_..._descriptor_t *`: Passed as a constant pointer to guarantee
 *    the caller's payload is read-only and will not be mutated during the deep copy.
 * 4. `kestrel_..._id_t *output_id`: Passed as a mutable pointer to a caller-owned
 *    struct. The builder injects the newly generated temporary ledger ID into this
 *    memory address upon successful registration.
 */

/* ================================================================
 * 6. DISCOVERY SOURCE REGISTRATION
 * ================================================================ */

/* Registers a discovery source with the topology builder. */
kestrel_status_t kestrel_topology_builder_register_source(kestrel_topology_builder_t *builder,
                                                          const kestrel_source_descriptor_t *source_descriptor,
                                                          kestrel_discovery_source_id_t *source_id);


/* ================================================================
 * 7. RESOURCE OBSERVATION REGISTRATION
 * ================================================================ */

/* Registers a physical-device observation. */
kestrel_status_t kestrel_topology_builder_register_physical_observation(
    kestrel_topology_builder_t *builder,
    kestrel_discovery_source_id_t reporting_source_id,
    const kestrel_physical_observation_descriptor_t *physical_descriptor,
    kestrel_physical_observation_id_t *output_id);


/* Registers an execution-target observation. */
kestrel_status_t kestrel_topology_builder_register_execution_observation(
    kestrel_topology_builder_t *builder,
    kestrel_discovery_source_id_t reporting_source_id,
    const kestrel_execution_observation_descriptor_t *execution_descriptor,
    kestrel_execution_observation_id_t *output_id);


/* Registers a memory-space observation. */
kestrel_status_t kestrel_topology_builder_register_memory_observation(
    kestrel_topology_builder_t *builder,
    kestrel_discovery_source_id_t reporting_source_id,
    const kestrel_memory_observation_descriptor_t *memory_descriptor,
    kestrel_memory_observation_id_t *output_id);


/* Registers a backend observation. */
kestrel_status_t kestrel_topology_builder_register_backend_observation(
    kestrel_topology_builder_t *builder,
    kestrel_discovery_source_id_t reporting_source_id,
    const kestrel_backend_observation_descriptor_t *backend_descriptor,
    kestrel_backend_observation_id_t *output_id);


/* ================================================================
 * 8. IDENTITY EVIDENCE REGISTRATION
 * ================================================================ */

/* Attaches a physical-resource identity claim to an existing physical observation. */
kestrel_status_t kestrel_topology_builder_register_physical_identity(
    kestrel_topology_builder_t *builder,
    kestrel_discovery_source_id_t reporting_source_id,
    kestrel_physical_observation_id_t observation_owner,
    const kestrel_identity_value_t *identity);


/* Attaches an execution-resource identity claim to an existing execution observation. */
kestrel_status_t kestrel_topology_builder_register_execution_identity(
    kestrel_topology_builder_t *builder,
    kestrel_discovery_source_id_t reporting_source_id,
    kestrel_execution_observation_id_t observation_owner,
    const kestrel_identity_value_t *identity);


/* ================================================================
 * 9. TOPOLOGY RELATIONSHIP REGISTRATION
 * ================================================================ */

/*
 * TOPOLOGY GRAPH EDGES:
 * Relationships construct a Directed Acyclic Graph (DAG) connecting the isolated
 * observations registered above.
 */

/*
 * BACKED_BY relationship.
 * Creates a vertical edge mapping a high-level software API interface (Execution)
 * down to its physical silicon (Physical).
 */
kestrel_status_t kestrel_topology_builder_register_backing(kestrel_topology_builder_t *builder,
                                                           kestrel_discovery_source_id_t reporting_source_id,
                                                           kestrel_execution_observation_id_t observation_owner,
                                                           kestrel_physical_observation_id_t physical_backer_id);


/*
 * SUBTARGET_OF relationship.
 * Creates hierarchical edges between execution targets (e.g., mapping Level Zero
 * subdevices to their parent root device).
 */
kestrel_status_t kestrel_topology_builder_register_subtarget(kestrel_topology_builder_t *builder,
                                                             kestrel_discovery_source_id_t reporting_source_id,
                                                             kestrel_execution_observation_id_t child_execution_id,
                                                             kestrel_execution_observation_id_t parent_execution_id);


/*
 * EXECUTION_MEMORY relationship.
 * Creates an edge mapping an execution unit to an addressable memory pool.
 * This explicitly does NOT dictate NUMA affinity, page access rights, exclusive ownership,
 * or hardware bandwidth; it merely records the discovery source's claim that the execution
 * target has an API-level pathway to address that memory block.
 */
kestrel_status_t kestrel_topology_builder_register_execution_memory(
    kestrel_topology_builder_t *builder,
    kestrel_discovery_source_id_t reporting_source_id,
    kestrel_execution_observation_id_t execution_id,
    kestrel_memory_observation_id_t memory_observation_id);


/* ================================================================
 * 10. DEVICE LOCATOR EVIDENCE REGISTRATION
 * ================================================================ */

/* Attaches PCI or DRM locator evidence to a physical observation. */
kestrel_status_t kestrel_topology_builder_register_physical_locator(
    kestrel_topology_builder_t *builder,
    kestrel_discovery_source_id_t reporting_source_id,
    kestrel_physical_observation_id_t physical_observation_id,
    const kestrel_physical_locator_descriptor_t *physical_locator_descriptor);


/* Attaches PCI or DRM locator evidence to an execution observation. */
kestrel_status_t kestrel_topology_builder_register_execution_locator(
    kestrel_topology_builder_t *builder,
    kestrel_discovery_source_id_t reporting_source_id,
    kestrel_execution_observation_id_t execution_observation_id,
    const kestrel_execution_locator_descriptor_t *execution_locator_descriptor);


kestrel_status_t kestrel_topology_builder_register_memory_identity(kestrel_topology_builder_t *builder,
                                                                   kestrel_discovery_source_id_t reporting_source_id,
                                                                   kestrel_memory_observation_id_t observation_owner,
                                                                   const kestrel_identity_value_t *identity);


kestrel_status_t kestrel_topology_builder_register_memory_locator(
    kestrel_topology_builder_t *builder,
    kestrel_discovery_source_id_t reporting_source_id,
    kestrel_memory_observation_id_t observation_owner,
    const kestrel_memory_locator_descriptor_t *locator_descriptor);

#endif /* KESTREL_TOPOLOGY_BUILDER_H */
```
