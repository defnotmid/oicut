package benchmark_support

import work "deps:oplat/work"
import common "../../common"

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

// Runs task(data, slot) once for each slot 0 ..< slots, each on a lane of its
// own: slot is the lane. The caller is inside on_lanes with that many lanes.
on_each_thread :: proc(slots: int, task: proc(data: rawptr, slot: int), data: rawptr) {
	assert(slots >= 1 && slots <= MAX_WORKERS)
	Each :: struct {
		task: proc(data: rawptr, slot: int),
		data: rawptr,
	}
	e := Each{task, data}
	common.lanes_run(slots, proc(p: rawptr) {
		e := (^Each)(p)
		lane, _ := work.lane_here()
		e.task(e.data, lane)
	}, &e)
}

// For a test program: `if on_lanes(threads, main) do return`, once main knows
// its thread count and before it does anything it must not do twice. It runs
// main again with that many lanes for oicut's parallel phases and returns
// true when that run is over; inside that run it returns false.
on_lanes :: proc(threads: int, program: proc()) -> (done: bool) {
	@(static) inside: bool
	if inside || threads <= 1 do return false
	inside = true
	common.run_on_lanes(threads, proc(p: rawptr) {
		(cast(proc())p)()
	}, rawptr(program))
	return true
}
