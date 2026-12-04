package benchmark_support

import work "deps:oplat/work"
import "base:intrinsics"

// Benchmark placement is optional and never changes codec scheduling policy.
// Unset VIDEO_CPUS leaves every thread's inherited affinity unchanged.
Pin_Error :: enum {
	None,
	Invalid_Worker_Count,
	Invalid_CPU_List,
	Duplicate_CPU,
	CPU_Not_Allowed,
	Affinity_Unavailable,
	Affinity_Changed,
	Slot_Mapping,
}

pin_error_description :: proc(err: Pin_Error) -> string {
	switch err {
	case .None:
		return ""
	case .Invalid_Worker_Count:
		return "worker count must be between 1 and 64"
	case .Invalid_CPU_List:
		return(
			"VIDEO_CPUS requires exactly workers decimal CPU IDs below 1024, without whitespace or signs" \
		)
	case .Duplicate_CPU:
		return "VIDEO_CPUS CPU IDs must be distinct"
	case .CPU_Not_Allowed:
		return "VIDEO_CPUS CPU is outside the initial permitted mask"
	case .Affinity_Unavailable:
		return "cannot set or read CPU affinity within the 1024-CPU envelope"
	case .Affinity_Changed:
		return "thread CPU affinity did not match the expected mask"
	case .Slot_Mapping:
		return "pinning requires one fixed caller/worker slot per item"
	}
	return "unknown benchmark pin error"
}

// The most slots a placement names.
MAX_WORKERS :: 64

// Runs task(data, slot) once for each slot 0 ..< slots, each on a thread of
// its own: the caller and the slots - 1 threads of a pool made with
// work.pool_init(pool, slots - 1). Each worker holds its thread at a barrier
// until every slot has run so no thread takes a second one.
on_each_thread :: proc(pool: ^work.Pool, slots: int, task: proc(data: rawptr, slot: int), data: rawptr) {
	assert(slots >= 1 && slots <= MAX_WORKERS)
	if pool == nil || slots == 1 {
		task(data, 0)
		return
	}
	assert(work.lane_count(pool) == slots)
	Barrier :: struct {
		task:           proc(data: rawptr, slot: int),
		data:           rawptr,
		slots, arrived: int,
	}
	Slot_Arg :: struct {
		barrier: ^Barrier,
		slot:    int,
	}
	b := Barrier{task, data, slots, 0}
	jobs: [MAX_WORKERS]work.Job
	args: [MAX_WORKERS]Slot_Arg
	run_slot :: proc(p: rawptr) {
		a := (^Slot_Arg)(p)
		b := a.barrier
		b.task(b.data, a.slot)
		intrinsics.atomic_add(&b.arrived, 1)
		for intrinsics.atomic_load(&b.arrived) < b.slots do intrinsics.cpu_relax()
	}
	for slot in 1 ..< slots {
		args[slot] = {barrier = &b, slot = slot}
		jobs[slot] = {procedure = run_slot, data = &args[slot]}
		// Jobs live on this stack until work.join finishes below.
		work.spawn(pool, (^work.Job)(rawptr(&jobs[slot])), .High)
	}
	task(data, 0)
	intrinsics.atomic_add(&b.arrived, 1)
	for intrinsics.atomic_load(&b.arrived) < b.slots do intrinsics.cpu_relax()
	for slot in 1 ..< slots do work.join(&jobs[slot])
}
