The most important thing to understand is that your two headers describe two different stages in Kestrel's understanding of a computer.

- `kestrel_topology_builder.h` describes how Kestrel collects information about hardware.
    
- `kestrel_topology.h` describes how Kestrel represents the hardware after that information has been reconciled and validated.
    

And the memory part makes much more sense once we understand why memory is represented independently of the devices that use it.

I'm going to explain the actual C types, why you introduced them, how they connect, and what the code is supposed to do.

# 1. First, imagine the computer Kestrel is examining

Suppose a computer has a CPU, system RAM, and a dedicated NVIDIA GPU with its own VRAM.

CPU

Performs computations

16 GB RAM

Stores data

NVIDIA GPU

Performs computations

8 GB VRAM

Stores data

Simplified machine example. The arrows represent ordinary associations, not ownership or guaranteed backend access.

Kestrel needs to represent the CPU, GPU, system RAM and VRAM. But it also needs to know how these resources relate to one another.

Why?

Imagine you want to run matrix multiplication. The CPU might perform the operation using AVX2, or the GPU might execute it through CUDA or Vulkan.

The memory containing your matrix could be in system RAM or device memory. Moving it might cost time. The execution implementation may have specific allocation and layout requirements.

Before Kestrel can eventually make intelligent execution decisions, it needs an accurate representation of the machine.

That is what topology is for.

But topology itself doesn't perform matrix multiplication or allocate tensor memory. Those are responsibilities of later subsystems.

# 2. Understanding `kestrel_topology.h`

This is the header defining the canonical topology representation.

Let's work through it from the top.

## A. Header guards and includes

```
#ifndef KESTREL_TOPOLOGY_H
#define KESTREL_TOPOLOGY_H

#include "kestrel_core.h"
#include <stdbool.h>
#include <stdint.h>
```

The first two lines are an include guard. They prevent the same header from being processed repeatedly in one translation unit.

`kestrel_core.h` supplies shared Kestrel types, including `kestrel_status_t`.

`stdbool.h` supplies `bool`.

`stdint.h` supplies fixed-width integer types, such as `uint32_t`, `uint64_t`, and `uint8_t`.

Then:

```
#define KESTREL_MAX_TOPOLOGY_NAME 128
#define KESTREL_MAX_VENDOR_NAME 64
#define KESTREL_MAX_IDENTITY_BYTES 64
```

These define fixed buffer capacities.

For instance, a resource name is stored in a 128-character array. That is the buffer capacity, including any terminating null byte needed for a C string.

The 64-byte identity buffer is not saying every identity has 64 meaningful bytes. The actual length is stored separately.

## B. Opaque types

```
typedef struct kestrel_topology_builder
    kestrel_topology_builder_t;

typedef struct kestrel_runtime_topology
    kestrel_runtime_topology_t;
```

Notice that we haven't defined the fields of either struct.

We are telling C that these types exist, without exposing their internal representations.

That is called an opaque type.

The builder represents a mutable object used while constructing the topology.

The runtime topology represents the final, immutable topology.

The caller can store pointers to these objects but cannot directly access their private arrays or internal state.

This allows Kestrel's implementation to change its internal storage without forcing users of the public API to depend on those details.

## C. Strongly typed IDs

```
typedef struct
{
    uint32_t value;
} kestrel_physical_device_id_t;
```

You repeat this pattern for four ID categories:

```
kestrel_physical_device_id_t
kestrel_execution_target_id_t
kestrel_backend_instance_id_t
kestrel_memory_space_id_t
```

Why not simply use `uint32_t` for everything?

Because all four entities have different meanings.

Suppose we have:

```
kestrel_physical_device_id_t p = {1};
kestrel_memory_space_id_t m = {1};
```

Both contain the number `1`.

But they identify entirely different categories of resource.

Using distinct struct types means you cannot accidentally pass `m` to a function expecting `kestrel_physical_device_id_t` without a C type diagnostic.

These are canonical IDs. We'll later distinguish them from the temporary observation IDs in the builder.

# 3. The classification enums

Enums let us describe what kind of resource we're dealing with.

## Compute class

```
typedef enum
{
    KESTREL_COMPUTE_CLASS_INVALID = 0,
    KESTREL_COMPUTE_CLASS_CPU,
    KESTREL_COMPUTE_CLASS_GPU,
    KESTREL_COMPUTE_CLASS_ACCELERATOR,
    KESTREL_COMPUTE_CLASS_UNKNOWN
} kestrel_compute_class_t;
```

This answers:

What broad category of computation resource is this?

For example:

|Resource|Compute class|
|---|---|
|CPU|CPU|
|NVIDIA GPU|GPU|
|NPU|ACCELERATOR|
|Unclassified resource|UNKNOWN|

`INVALID` indicates an unusable enum value; `UNKNOWN` is a valid representation of information not established.

They are not interchangeable.

## GPU integration

```
typedef enum
{
    KESTREL_GPU_INTEGRATION_INVALID = 0,
    KESTREL_GPU_INTEGRATION_UNKNOWN,
    KESTREL_GPU_INTEGRATION_INTEGRATED,
    KESTREL_GPU_INTEGRATION_NON_INTEGRATED
} kestrel_gpu_integration_t;
```

This describes whether a GPU is classified as integrated or non-integrated.

For instance, an integrated GPU might be built into a processor package, whereas a non-integrated GPU may be a discrete graphics card.

Here's an important subtlety:

Integrated does not automatically mean that all memory is shared in a way every backend can freely access.

And non-integrated does not automatically prove that every byte of reported device-local memory is exclusive VRAM.

That information cannot be derived from this enum alone.

## Backend family

```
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

This answers:

Which implementation family exposes the execution path?

For example, Scalar and AVX2 might target CPU execution, while Vulkan and CUDA might provide different execution paths to a GPU.

The enum describes the vocabulary. It does not prove that all five operational backends are implemented.

# 4. Now the memory enums

This is one of the areas I want you to understand thoroughly.

```
typedef enum
{
    KESTREL_MEMORY_KIND_INVALID = 0,
    KESTREL_MEMORY_KIND_SYSTEM,
    KESTREL_MEMORY_KIND_DEVICE_LOCAL,
    KESTREL_MEMORY_KIND_UNKNOWN
} kestrel_memory_kind_t;
```

This classifies a memory domain.

Let's break down the options.

SYSTEM describes system-memory resources, such as a reported system RAM domain.

DEVICE_LOCAL describes memory reported as local to an execution device or accelerator.

UNKNOWN means we have a memory domain but don't have enough information to classify it further.

`DEVICE_LOCAL` does not necessarily mean dedicated physical VRAM.

For example, an integrated GPU may expose device-local memory characteristics even when the underlying storage is shared system memory.

So `memory_kind` is a classification, not proof of physical ownership or backend access rights.

# 5. The four canonical resource structs

Now we get to the actual records.

## Physical device

```
typedef struct
{
    kestrel_physical_device_id_t id;
    kestrel_compute_class_t compute_class;
    char name[KESTREL_MAX_TOPOLOGY_NAME];
    char vendor[KESTREL_MAX_VENDOR_NAME];
    kestrel_gpu_integration_t gpu_integration;
} kestrel_physical_device_t;
```

This represents an underlying physical compute resource.

An example might be:

```
ID: P1
Compute class: GPU
Name: NVIDIA RTX GPU
Vendor: NVIDIA
GPU integration: NON_INTEGRATED
```

The name is descriptive information, not unique identity.

Two identical GPUs can have identical names.

## Execution target

```
typedef struct
{
    kestrel_execution_target_id_t id;
    kestrel_compute_class_t compute_class;
    char name[KESTREL_MAX_TOPOLOGY_NAME];
    kestrel_gpu_integration_t gpu_integration;
} kestrel_execution_target_t;
```

This is a selectable destination for computation.

It might represent a whole GPU or a partition of a GPU.

Why don't we simply put the physical-device ID inside it?

Because an execution target may have zero, one, or multiple known physical backers.

For instance, a device group may conceptually represent several physical resources.

The relationship is represented separately.

## Backend instance

```
typedef struct
{
    kestrel_backend_instance_id_t id;
    kestrel_backend_family_t family;
    kestrel_execution_target_id_t execution_target_id;
} kestrel_backend_instance_t;
```

This represents an execution backend bound to a specific execution target.

Suppose the same GPU execution target can be accessed through CUDA and Vulkan.

We might have:

```
B1:
    Family: CUDA
    Execution target: E1

B2:
    Family: VULKAN
    Execution target: E1
```

Both reference the same canonical execution target E1, provided reconciliation established that equivalence.

Each backend instance points to exactly one execution target.

Now the fourth struct is the one you've been confused about.

# 6. Understanding `kestrel_memory_space_t` properly

Here's your actual struct:

```
typedef struct
{
    kestrel_memory_space_id_t id;
    kestrel_memory_kind_t kind;
    char name[KESTREL_MAX_TOPOLOGY_NAME];
    bool capacity_known;
    uint64_t capacity_bytes;
} kestrel_memory_space_t;
```

What exactly is this?

A memory space represents a memory domain that Kestrel has identified.

It does not represent an allocation.

It does not represent a C pointer.

It does not represent a tensor.

It does not necessarily represent one physical RAM module, one chip, or one GPU.

It represents a memory resource/domain at the level the topology model needs to describe.

Let's examine each field.

### `id`

```
kestrel_memory_space_id_t id;
```

This is the canonical identifier for this memory space.

For example, `M1` or `M2`.

### `kind`

```
kestrel_memory_kind_t kind;
```

This describes the memory class.

For example:

```
KESTREL_MEMORY_KIND_SYSTEM
```

or:

```
KESTREL_MEMORY_KIND_DEVICE_LOCAL
```

### `name`

```
char name[KESTREL_MAX_TOPOLOGY_NAME];
```

A human-readable description such as:

```
System RAM NUMA node 0
```

or:

```
Vulkan memory heap 0
```

The name is descriptive. It's not a unique hardware identity.

### `capacity_known`

```
bool capacity_known;
```

This field asks:

Do we actually know the reported capacity of this memory domain?

Suppose Vulkan reports a heap capacity of 8 GiB.

Then:

```
capacity_known = true;
```

But what if another discovery source reports a memory domain without exposing its capacity?

Then:

```
capacity_known = false;
```

Kestrel should not invent an answer.

### `capacity_bytes`

```
uint64_t capacity_bytes;
```

If capacity is known, this stores the reported number of bytes.

For 8 GiB:

```
capacity_bytes = 8ULL * 1024 * 1024 * 1024;
```

The distinction between these two fields is important.

|`capacity_known`|`capacity_bytes`|Meaning|
|---|---|---|
|`true`|8 GiB in bytes|Source reports 8 GiB|
|`false`|0|Capacity is unknown|
|`true`|0|Source reports zero capacity, subject to validation|

Capacity is not free memory.

An 8 GiB memory domain might have only 2 GiB currently available.

This struct doesn't tell us that.

It also doesn't provide bandwidth, allocation permissions, or backend compatibility.

### Why isn't an execution-target ID included?

Notice that your memory space has no field such as:

```
kestrel_execution_target_id_t owner;
```

That's intentional.

Because memory spaces and execution targets don't have a universal one-to-one ownership relationship.

We'll see exactly how you represent their association next.

# 7. The three relationship structs

These are crucial because they let you connect resources without forcing assumptions into the resource structs themselves.

## Relationship 1 — Physical backing

```
typedef struct
{
    kestrel_execution_target_id_t execution_target_id;
    kestrel_physical_device_id_t physical_device_id;
} kestrel_physical_execution_relation_t;
```

Meaning:

> This execution target is backed by this physical device.

For instance:

```
Execution Target E1
        |
        | BACKED_BY
        v
Physical Device P1
```

## Relationship 2 — Execution hierarchy

```
typedef struct
{
    kestrel_execution_target_id_t child_target_id;
    kestrel_execution_target_id_t parent_target_id;
} kestrel_execution_hierarchy_relation_t;
```

Meaning:

> This execution target is a subtarget of another execution target.

For example, an accelerator might expose an entire GPU as one target and a partition as a nested execution target.

```
Execution Target E1: Whole GPU
          |
          | SUBTARGET_OF (child -> parent)
          ^
Execution Target E2: GPU partition
```

In terms of the actual struct, E2 would be the child and E1 would be the parent.

## Relationship 3 — Execution-memory association

This is the important one:

```
typedef struct
{
    kestrel_execution_target_id_t execution_target_id;
    kestrel_memory_space_id_t memory_space_id;
} kestrel_execution_memory_relation_t;
```

It says:

> This execution target has a structural association with this memory space.

Suppose a CPU and integrated GPU both have a reported association with one system-memory domain.

E1 · CPU

E2 · GPU

M1 · System Memory

Two execution targets associated with one memory space

The canonical relations could contain:

```
EXECUTION_MEMORY(E1, M1)
EXECUTION_MEMORY(E2, M1)
```

That's perfectly representable.

Now imagine a GPU associated with multiple memory domains:

```
EXECUTION_MEMORY(E3, M2)
EXECUTION_MEMORY(E3, M3)
```

Also representable.

This is why your design keeps memory spaces separate.

One execution target can be associated with multiple memory spaces, and one memory space can be associated with multiple execution targets.

And these relationships do not prove that an execution backend can allocate from, read, write, or directly access every associated memory space.

That legality is established later through storage-provider and capability mechanisms.

# 8. Memory-space identity: why does it exist?

Your header also contains:

```
typedef enum
{
    KESTREL_IDENTITY_KIND_INVALID = 0,
    KESTREL_IDENTITY_KIND_NVIDIA_GPU_UUID,
    KESTREL_IDENTITY_KIND_CUDA_DEVICE_UUID,
    KESTREL_IDENTITY_KIND_VULKAN_DEVICE_UUID,
    KESTREL_IDENTITY_KIND_NVIDIA_MIG_UUID,
    KESTREL_IDENTITY_KIND_LEVEL_ZERO_DEVICE_UUID,

    KESTREL_IDENTITY_KIND_NVDIMM_NAMESPACE_UUID,
    KESTREL_IDENTITY_KIND_CXL_PERSISTENT_REGION_UUID
} kestrel_identity_kind_t;
```

The first identity kinds concern GPU and execution resources.

The last two concern particular persistent-memory objects.

Why?

Because sometimes a discovery source provides a meaningful identifier for a memory resource independently of the processor using it.

For example, a particular NVDIMM namespace may have a UUID.

That is useful identity evidence about the memory object.

It is not the same as saying:

```
The memory has index 0.
```

An index is normally a locator within some enumeration.

A UUID with defined resource-identity semantics can be identity evidence.

But these memory UUID kinds do not mean every system RAM domain or Vulkan memory heap has a globally meaningful UUID.

## How identity values are stored

```
typedef struct
{
    kestrel_identity_kind_t identity_kind;
    uint8_t length;
    uint8_t bytes[KESTREL_MAX_IDENTITY_BYTES];
} kestrel_identity_value_t;
```

For example:

```
Kind: NVDIMM_NAMESPACE_UUID
Length: 16
Bytes: [16-byte UUID]
```

The kind defines the namespace and expected interpretation.

The length tells us how many bytes are meaningful.

The byte buffer holds the value.

For the two approved memory UUID kinds, the Slice 2 contract requires 16 bytes and rejects all-zero UUID values.

Two identical byte sequences with incompatible identity kinds cannot automatically be declared equal.

That requires an approved cross-namespace comparison rule.

# 9. What are the identity metadata structs?

These are the last major data structures in `kestrel_topology.h`.

```
typedef struct
{
    kestrel_physical_device_id_t physical_device_id;
    kestrel_identity_value_t identity;
} kestrel_physical_identity_metadata_t;
```

There's also:

```
typedef struct
{
    kestrel_execution_target_id_t execution_target_id;
    kestrel_identity_value_t identity;
} kestrel_execution_identity_metadata_t;
```

And:

```
typedef struct
{
    kestrel_memory_space_id_t memory_space_id;
    kestrel_identity_value_t identity;
} kestrel_memory_identity_metadata_t;
```

These associate selected retained identity metadata with final canonical resources.

Why separate them from the resource structs?

Because a resource can have multiple pieces of identity evidence, and not every resource will have any such identity metadata.

A single `uuid` field inside `kestrel_memory_space_t` would be a poor representation of those possibilities.

For example:

```
Canonical Memory Space M1
    |
    +-- Retained identity metadata
            |
            +-- Kind: NVDIMM_NAMESPACE_UUID
            +-- Value: [16 bytes]
```

Not every raw discovery claim has to survive into the final topology.

The intention is that normalized, selected identity metadata can survive finalization while temporary builder-only evidence is released.

# 10. The functions at the end of `kestrel_topology.h`

```
kestrel_status_t kestrel_topology_builder_create(
    kestrel_topology_builder_t **builder);
```

This creates a builder object.

Why a double pointer?

Because the function needs to assign the newly created builder pointer back to the caller.

For example:

```
kestrel_topology_builder_t *builder = NULL;

kestrel_status_t status =
    kestrel_topology_builder_create(&builder);
```

On success, `builder` points to the newly created object.

Likewise:

```
void kestrel_topology_builder_destroy(
    kestrel_topology_builder_t **builder);
```

Destroys the builder and sets the caller's pointer to NULL.

And:

```
void kestrel_runtime_topology_destroy(
    kestrel_runtime_topology_t **topology);
```

Destroys the final topology object.

Notice something important: this header currently declares lifecycle functions, but it does not yet declare the complete topology-finalization and read-only query API.

Those are later parts of KES-004.

# 11. Now let's understand `kestrel_topology_builder.h`

We've discussed what the final topology looks like.

But how do we get there?

Imagine Vulkan tells Kestrel:

> I found a GPU, and this GPU reports a particular memory heap.

Should Kestrel immediately create the final canonical GPU and memory records?

No.

Because CUDA or Linux sysfs might report related resources differently, and we haven't yet reconciled their identities.

Instead, we create observations.

That's the purpose of the builder header you attached.

## Discovery sources

```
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
```

A discovery source identifies who supplied the report.

For example:

```
S1 = Vulkan
S2 = CUDA Driver
S3 = Linux sysfs
```

A discovery source is not a physical device.

It is the provenance of the evidence.

## Temporary builder-local IDs

Your builder header defines:

```
kestrel_discovery_source_id_t
kestrel_physical_observation_id_t
kestrel_execution_observation_id_t
kestrel_memory_observation_id_t
kestrel_backend_observation_id_t
```

These are completely different from the canonical IDs in `kestrel_topology.h`.

This distinction is central.

|Builder stage|Final topology stage|
|---|---|
|Physical observation P1|Canonical physical device ID|
|Execution observation E1|Canonical execution target ID|
|Memory observation M1|Canonical memory space ID|
|Backend observation B1|Canonical backend instance ID|

Even if the numbers coincide, they belong to different object lifetimes and namespaces.

A builder can collect several observations that later reconcile to one canonical resource.

# 12. The memory observation descriptor

Here's the builder-side representation:

```
typedef struct
{
    kestrel_memory_kind_t kind;
    char name[KESTREL_MAX_TOPOLOGY_NAME];
    bool capacity_known;
    uint64_t capacity_bytes;
} kestrel_memory_observation_descriptor_t;
```

Does this look familiar?

Compare it to the final `kestrel_memory_space_t`:

```
typedef struct
{
    kestrel_memory_space_id_t id;
    kestrel_memory_kind_t kind;
    char name[KESTREL_MAX_TOPOLOGY_NAME];
    bool capacity_known;
    uint64_t capacity_bytes;
} kestrel_memory_space_t;
```

They're very similar.

The major visible difference is that the final record has its canonical ID.

Why doesn't the builder descriptor include an observation ID?

Because the builder assigns the temporary ID when the observation is successfully registered.

The caller provides a description of what a discovery source reported.

The builder validates and stores its own copy.

The output ID identifies that registered observation.

Let's walk through an example.

# 13. Complete memory example using your actual builder API

Suppose Vulkan finds an NVIDIA GPU and reports a device-local memory heap of 8 GiB.

Assume we've already created the builder and registered the Vulkan source as `S1`.

## Step 1 — Register an execution observation

The Vulkan adapter describes the GPU execution resource.

```
kestrel_execution_observation_descriptor_t exec = {0};

exec.compute_class = KESTREL_COMPUTE_CLASS_GPU;
exec.gpu_integration =
    KESTREL_GPU_INTEGRATION_NON_INTEGRATED;

kestrel_execution_observation_id_t E1 = {0};

kestrel_topology_builder_register_execution_observation(
    builder,
    S1,
    &exec,
    &E1
);
```

If registration succeeds, E1 is a builder-local execution observation.

Conceptually:

```
S1: Vulkan
    |
    +-- E1: GPU execution observation
```

## Step 2 — Register a memory observation

Now Vulkan reports an 8 GiB device-local memory heap.

```
kestrel_memory_observation_descriptor_t mem = {0};

mem.kind = KESTREL_MEMORY_KIND_DEVICE_LOCAL;
mem.capacity_known = true;
mem.capacity_bytes = 8ULL * 1024 * 1024 * 1024;

kestrel_memory_observation_id_t M1 = {0};

kestrel_topology_builder_register_memory_observation(
    builder,
    S1,
    &mem,
    &M1
);
```

Now we have:

```
S1: Vulkan
    |
    +-- E1: GPU execution observation
    |
    +-- M1: Memory observation
```

Important: Registering M1 has not automatically linked it to E1.

And it has not allocated any bytes.

We've only stored a report about a memory domain.

## Step 3 — Register the execution-memory relationship

If Vulkan's report establishes an association between E1 and M1, we record that explicitly.

```
kestrel_topology_builder_register_execution_memory(
    builder,
    S1,
    E1,
    M1
);
```

That gives us:

```
E1 -- EXECUTION_MEMORY -- M1
```

This is structural information.

It does not claim exclusive ownership, arbitrary access permission, or successful future allocations.

## Step 4 — Register the memory locator

Now we reach the part you've been asking about.

Vulkan called this memory heap heap 0.

We want to record that fact.

But another Vulkan device might also have a heap zero.

Therefore we need two pieces of information:

- The memory observation we're describing: M1.
    
- The execution observation whose heap enumeration produced the index: E1.
    

Your builder header defines:

```
typedef struct
{
    kestrel_execution_observation_id_t scope_execution_id;
    uint32_t index;
} kestrel_device_scoped_memory_locator_t;
```

Then it defines a tagged union:

```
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
```

And finally:

```
typedef struct
{
    kestrel_memory_locator_value_t value;
} kestrel_memory_locator_descriptor_t;
```

So to describe heap zero:

```
kestrel_memory_locator_descriptor_t loc = {0};

loc.value.kind = KESTREL_MEMORY_LOCATOR_KIND_VULKAN_HEAP;

loc.value.address.device_scoped.scope_execution_id = E1;
loc.value.address.device_scoped.index = 0;

kestrel_topology_builder_register_memory_locator(
    builder,
    S1,
    M1,
    &loc
);
```

These calls are illustrative usage of the declared API; their return statuses need to be checked in real code, and the current supplied `kestrel_topology.c` does not yet implement these registration functions.

Let's now visualise exactly what we've registered.

Discovery Source S1: Vulkan

Execution E1

GPU

Memory M1

8 GiB heap

Separate relationship record

EXECUTION_MEMORY(E1, M1)

Locator evidence attached to M1

|   |   |
|---|---|
|Owner|M1|
|Kind|`VULKAN_HEAP`|
|Execution scope|E1|
|Index|0|

Here is what each field means.

M1 means the locator evidence describes memory observation M1.

E1 means Vulkan assigned the index while enumerating the heaps of execution observation E1.

0 is the index Vulkan gave that heap.

That's all.

No memory allocation occurred.

No physical memory ownership was proved.

No cross-source reconciliation occurred.

And crucially, registering the memory locator did not replace the separate `EXECUTION_MEMORY` relationship.

# 14. Why does the memory locator use a union?

Look carefully at this part:

```
union
{
    uint32_t linux_numa_node_id;
    uint32_t linux_cxl_region_id;
    kestrel_device_scoped_memory_locator_t device_scoped;
} address;
```

Why are there three alternatives?

Because different discovery mechanisms locate memory differently.

## Linux NUMA memory

Linux might report:

```
NUMA node 0
```

Then the locator is:

```
loc.value.kind =
    KESTREL_MEMORY_LOCATOR_KIND_LINUX_NUMA_NODE;

loc.value.address.linux_numa_node_id = 0;
```

There is no `scope_execution_id` for this locator kind.

The node number is interpreted in the reporting Linux context.

## Linux CXL region

Linux might report:

```
CXL region 2
```

Then:

```
loc.value.kind =
    KESTREL_MEMORY_LOCATOR_KIND_LINUX_CXL_REGION;

loc.value.address.linux_cxl_region_id = 2;
```

Again, no execution scope.

## Vulkan heap

Vulkan reports a heap numbered within a particular device's heap list.

Therefore:

```
loc.value.kind =
    KESTREL_MEMORY_LOCATOR_KIND_VULKAN_HEAP;

loc.value.address.device_scoped.scope_execution_id = E1;
loc.value.address.device_scoped.index = 0;
```

## Level Zero local memory

Level Zero can report memory properties using API-local ordinals.

This also uses `device_scoped`, but with the `LEVEL_ZERO_LOCAL` kind and an appropriate same-source execution observation.

### Why the enum is essential

The `union` stores alternative representations using overlapping storage.

Only the member selected by `kind` has semantic meaning.

|Locator kind|Meaningful union member|Needs execution scope?|
|---|---|---|
|`LINUX_NUMA_NODE`|`linux_numa_node_id`|No|
|`LINUX_CXL_REGION`|`linux_cxl_region_id`|No|
|`VULKAN_HEAP`|`device_scoped`|Yes|
|`LEVEL_ZERO_LOCAL`|`device_scoped`|Yes|

The builder must check `kind` before interpreting the union.

Also, index zero is valid. The INVALID enum member has the value zero, but that doesn't make numerical heap index zero invalid.

# 15. How physical and execution locators differ

Your builder header has another tagged union:

```
typedef struct
{
    kestrel_locator_kind_t kind;

    union
    {
        kestrel_drm_locator_t drm_locator;
        kestrel_pci_bdf_locator_t pci_bdf_locator;
    } address;
} kestrel_locator_value_t;
```

This one is for physical-device and execution-target observations.

It supports:

- PCI domain:bus:device.function addresses.
    
- Linux DRM device nodes.
    

For example:

```
PCI 0000:01:00.0
```

That may be attached to a physical observation or an execution observation.

These locators are different from Vulkan memory heap indices.

A PCI address locates a device in a system's PCI topology.

A Vulkan heap index locates a memory-heap entry inside a particular API-reported device's memory properties.

That's why they're represented using different enums and descriptors.

# 16. The remaining observation and registration functions

Let's group your builder API rather than reading fourteen function prototypes in isolation.

|Group|Functions|What they create|
|---|---|---|
|Source|`register_source`|An S observation source|
|Resource observations|`register_physical_observation`, `register_execution_observation`, `register_memory_observation`, `register_backend_observation`|P, E, M, B records|
|Identity evidence|`register_physical_identity`, `register_execution_identity`, `register_memory_identity`|Identity claims attached to P, E, M|
|Locator evidence|`register_physical_locator`, `register_execution_locator`, `register_memory_locator`|Locator claims attached to P, E, M|
|Relationships|`register_backing`, `register_subtarget`, `register_execution_memory`|Relations between existing observations|

Fourteen functions in total.

A backend observation is slightly different because its descriptor already contains an execution-observation ID. A backend instance must target exactly one execution target.

All evidence and relationship references must be validated against existing records, with the approved same-source ownership rules.

The builder doesn't automatically create a memory observation when you create a GPU observation.

It doesn't automatically infer a structural relation when you attach a locator.

And it doesn't merge observations from different sources during registration.

That's deliberate.

# 17. What happens after all this evidence is collected?

Imagine Vulkan and CUDA both reported the same underlying NVIDIA GPU.

We have two source-local sets of observations.

```
Vulkan source S1:
    E1: GPU execution observation
    M1: Memory observation

CUDA source S2:
    E2: GPU execution observation
    M2: Memory observation
```

Even if both report a memory capacity of 8 GiB, that does not establish that M1 and M2 are the same underlying memory resource.

The observations could overlap.

They could describe different accounting domains.

They could refer to the same underlying physical storage through different APIs.

Reconciliation must evaluate available evidence according to approved comparison rules.

We should not simply sum the reported capacities and announce that the machine has 16 GiB of distinct GPU memory.

The eventual process looks like:

```
Discovery sources
        |
        v
Builder observations
        |
        v
Identity / locator / relationship evidence
        |
        v
Reconciliation
        |
        v
Canonical resource mapping
        |
        v
Canonical relation validation
        |
        v
Immutable runtime topology
```

The resulting canonical topology uses the structs from `kestrel_topology.h`.

Some normalized identity metadata may be retained.

Temporary builder IDs and construction evidence are not the same thing as canonical runtime resource identities.

# 18. One final memory distinction: topology vs allocation

Suppose finalization produces a canonical memory space M1.

Are we now able to store tensor weights in it?

Not just because M1 exists.

We still need a suitable memory provider.

Memory Space M1

Where bytes may reside

Provider / Allocator

How a compatible allocation is created and managed

Storage

The particular allocation that owns or refers to allocated bytes

Tensor

The numerical interpretation: shape, dtype, strides and offset

Let's imagine M1 is a memory domain reported as system RAM.

Later, KES-005 might provide a host allocation provider that creates storage associated with that domain.

A tensor descriptor could then reference the storage and interpret its bytes as FP32 values.

On a GPU, CUDA and Vulkan providers may use different native allocation representations even if topology relates them to the same underlying memory domain.

That's why Kestrel doesn't put pointers or Vulkan buffers inside `kestrel_memory_space_t`.

And it's why the topology doesn't directly tell us whether an operator can consume a particular allocation.

That is handled by storage providers and backend capabilities.

# 19. All the memory concepts together

This is the table I would keep beside you when working on the header.

|Concept|What it really means|
|---|---|
|Memory Space|A canonical memory domain in the final topology|
|Memory Observation|A discovery source's report about a memory domain|
|Memory Kind|Classification: SYSTEM, DEVICE_LOCAL or UNKNOWN|
|Memory Capacity|Reported total capacity, when known—not free memory|
|Memory Identity|Identity evidence in a defined namespace, such as an NVDIMM UUID|
|Memory Locator|How a source addresses or enumerates an observed memory resource|
|Locator Owner|The memory observation receiving the locator evidence|
|Execution Scope|The execution observation whose API enumeration gives meaning to a locator index|
|Execution-Memory Relation|A separately reported structural association between execution and memory observations|
|Provider|Mechanism for allocating and managing storage in a memory space|
|Storage|An actual allocation/resource, separate from the memory domain itself|

## Three things I particularly want you to retain

First: `kestrel_memory_space_t` is not an allocation. It describes a memory domain, independently of tensors and allocation providers.

Second: `kestrel_memory_observation_id_t` identifies a temporary report, while `kestrel_memory_space_id_t` identifies a canonical memory resource after successful reconciliation and finalization.

Third: For a Vulkan memory locator:

```
Owner = M1
Scope = E1
Index = 0
```

means that M1 was reported as heap zero within E1's Vulkan memory-heap enumeration.

It doesn't automatically mean E1 owns M1, that E1 has permission to access all of M1, or that M1 is globally identifiable by the number zero.

And that's why the `EXECUTION_MEMORY(E1, M1)` relationship remains a separate record.

## Where the actual implementation stands

Everything above describes the approved design in your two headers.

In the last uploaded `kestrel_topology.c`, the builder and runtime topology structs are still placeholders containing `int reserved`, and the implemented functions are basic creation/destruction routines.

So the observation registration, identity and locator storage, relationships, reconciliation, and finalized topology still need their C implementations.

That's precisely the KES-004 work we're undertaking now.

If you understand the distinction between a memory domain, a source's observation of that domain, a locator used to describe the observation, and a later actual allocation, then you've understood the essential memory architecture in these headers.