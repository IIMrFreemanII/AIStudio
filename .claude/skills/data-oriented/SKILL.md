---
name: data-oriented
description: Data-oriented design rules for AIStudio. Use when designing or implementing any feature that processes many items or runs per frame or per sample — the Render3D renderer (always), GPU/Metal code, mesh, image, audio or video processing, the graph runtime, long chat transcripts, importers and loaders — and when writing worker briefs or reviewing diffs for such code. Covers flat SoA streams, index handles, one buffer per stream with range tables, batch processing, no per-frame allocation, known GPU struct sizes, settings as plain data, and measuring. Skip for one-off UI layout, copy text and small glue code.
---

# Data-oriented design in AIStudio

The user asked on 2026-12-01 that features follow data-oriented rules. Since 2026-11-09 they have asked for code that is "fast and efficient". Hot paths are designed around the data and how it's read, not around objects.

## When this applies

- **Always:** `Sources/Render3D` (the Metal 4 PBR renderer) and anything that feeds it, such as loaders, agent render tools and turntables.
- **Hot paths elsewhere:** per-frame, per-sample or per-element code. Examples: mesh and texture processing, audio and video buffers, GPU and MLX glue, graph execution, large lists, and chat transcripts. See the `chat-performance` memory for what made long chats slow.
- **Model design for new features:** settings and state as plain value structs, and references as indices. This holds even when the code isn't hot.
- **Not for:** one-off SwiftUI layout, wording, and small glue code. Don't contort simple code.

## The rules

1. **Data first.**
   - Write down the data layouts, and the transforms from input to output arrays, before writing code.
   - Code is functions over arrays.
   - Use no class hierarchies, and no per-object protocol calls or `any Protocol` arrays on hot paths.
   - Classes only own lifetimes, such as GPU resources and files.
2. **Flat streams by access pattern: struct of arrays, hot and cold split.**
   - Group fields that are read together. Keep fields that other passes read apart.
   - Example: positions are their own stream, because depth, shadows, ray tracing and picking read only those. Normals, tangents, UVs and colours share another. Names and source info are cold: keep them off the hot arrays.
3. **Indices, not references.**
   - Things refer to each other by `Int32` index into a table. Wrap the index in a small typed struct (`struct MaterialID { var raw: Int32 }`) when mixing them up is a risk.
   - No object graphs, optional chains, or dictionaries keyed by objects on hot paths.
   - Dense indices beat `Dictionary` lookups in loops.
4. **One buffer per stream; ranges and tables.**
   - A sub-item is a range into shared streams, for example a primitive's `indexOffset, indexCount, vertexOffset, material`.
   - Materials, lights and instances are tables, uploaded as one GPU buffer each and indexed by id.
   - Textures are a bindless table.
   - A draw or dispatch is "range + ids". That leads straight to GPU-driven work (indirect draws, mesh shaders).
5. **Batches, not items.**
   - Handle all items of a kind in one loop: bake all transforms, upload all textures, cull all meshlets.
   - Sort work lists once by key (pipeline, then material), then walk them.
   - Don't call a function per item that sets up state each time.
6. **Where there's one, there are many.**
   - APIs take and return arrays: render several cameras in one command buffer, draw pins as one instance array, keep lights in one table.
   - A single-item call is a convenience wrapper over the array form.
7. **No allocation in the loop.**
   - Per-frame data comes from a preallocated ring, sized for frames in flight (3).
   - Reuse render targets and scratch buffers by size.
   - Build work lists when the inputs change, not every frame.
   - In Swift: `reserveCapacity`, reuse arrays (`removeAll(keepingCapacity: true)`), no closures capturing per item, and no `map`/`filter` chains building temporary arrays in tight loops. Use `withUnsafe(Mutable)BufferPointer` where profiling shows bounds checks matter.
8. **Known sizes.**
   - Every struct shared with the GPU has an explicit layout, mirrored in MSL with a comment pointing at the twin.
   - Back it with a Swift test asserting `MemoryLayout<T>.size` and `.stride`, and `static_assert(sizeof(T) == N)` in the .metal file.
   - Gotcha: Swift's `SIMD3<Float>` has a stride of 16 bytes. For a 12-byte stream, use a flat `[Float]`, a packed struct of three `Float`s, or `packed_float3` on the MSL side.
   - Compress (octahedral or half normals, unorm16 UVs, 16-bit indices) only after measuring.
9. **State is data.**
   - Settings (view mode, environment, lights, post effects, camera, and node or job parameters) are plain `Sendable`, `Equatable`, `Codable` value structs.
   - The work is a function such as `render(sceneData, settings, camera) → frame`. The UI and the agents' tools only edit the structs.
   - That makes the logic testable without a GPU or a window, and makes agent tools trivial.
10. **Measure.**
    - Each change to a hot path adds or updates a timing check on a fixture, for example: GPU frame time from Metal counters or timestamps, load and upload time, or per-item cost.
    - Print the numbers in the test output. Assert only loose upper bounds, so tests don't flake.
    - Layout choices in a PR description cite numbers.

## How to apply

**Designing.** Before code, list:
- the streams and tables, with element types and byte sizes;
- what reads and writes each;
- the work lists and their sort keys;
- what is allocated once and what per change (never per frame).

Put this in the PR description.

**Delegating** (with the `delegate` skill). Paste this block into every worker brief for code it covers, under "Design":

> Follow the project's data-oriented rules (.claude/skills/data-oriented/SKILL.md):
> - flat struct-of-arrays streams split by access pattern;
> - Int32 index handles, not references;
> - one buffer per stream with range and id tables;
> - batch loops, and array-taking APIs;
> - no allocation per frame or per item in loops;
> - GPU structs with size and stride tests and MSL `static_assert`s;
> - settings as plain value structs;
> - a timing check on a fixture.
>
> The layouts below are decided; don't add per-object classes or protocols.

**Reviewing.** Check the diff against this list:
- [ ] No new class or protocol per item on a hot path. No `[any P]` iterated per frame.
- [ ] Streams are split by who reads them. Cold fields are off the hot arrays.
- [ ] Cross-references are indices, and there are no dictionaries in loops.
- [ ] One buffer per stream, with draws and jobs expressed as ranges and ids.
- [ ] Loops process batches. Work lists are sorted once and rebuilt only on change.
- [ ] Nothing allocates per frame, per sample or per item inside loops (no temporary arrays, closures or buffers).
- [ ] GPU structs have size and stride tests and `static_assert`s. No `SIMD3` sits in a tightly packed stream by mistake.
- [ ] Settings and state are value structs, and the logic is testable without a GPU or UI.
- [ ] There's a timing check, and the PR cites its numbers.

Note any deliberate exception in the code with a one-line reason. Simple, cold code doesn't need to be bent to fit.

## Related

- **Plan:** the renderer plan and its PR list are in memory: `metal4-pbr-renderer`.
- **Tests:** run only the related tests (the `related-tests` skill). Build Debug while iterating.
