package benchmark_support

import work "deps:oplat/work"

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

// A test program is serial code: `if on_lanes(threads, main) do return`, once
// main knows its thread count and before it does anything it must not do
// twice, runs main again as lane 0 of that many lanes and returns true when
// that run is over; inside that run it returns false. oicut's calls with
// parallel work are made by every lane (README, "Lanes"), so the program
// makes each through every_lane, and the other lanes wait here for them.
on_lanes :: proc(threads: int, program: proc()) -> (done: bool) {
	@(static) inside: bool
	if inside || threads <= 1 do return false
	inside = true
	work.run_lanes(threads, proc(p: rawptr) {
		if lane, _ := work.lane_here(); lane == 0 {
			(cast(proc())p)()
			over: Lane_Call
			work.lane_broadcast(&over)
			return
		}
		for {
			c: Lane_Call
			work.lane_broadcast(&c)
			if c.call == nil do return
			c.call(c.data)
			work.lane_sync()
		}
	}, rawptr(program))
	return true
}

@(private)
Lane_Call :: struct {
	call: proc(data: rawptr),
	data: rawptr,
}

// Makes call(data) on every lane of on_lanes, and on the caller alone
// outside it. The call keeps lane 0's results: `if lane0() do data.x = x`.
// It returns when every lane has made the call, so data may be the caller's
// stack.
every_lane :: proc(data: ^$T, call: proc(data: ^T)) {
	c := Lane_Call{cast(proc(data: rawptr))call, data}
	work.lane_broadcast(&c)
	call(data)
	work.lane_sync()
}

lane0 :: proc() -> bool {
	lane, _ := work.lane_here()
	return lane == 0
}

// Runs task(data, slot) once for each slot 0 ..< slots, each on a lane of its
// own: slot is the lane. The caller is inside on_lanes with that many lanes.
on_each_thread :: proc(slots: int, task: proc(data: rawptr, slot: int), data: rawptr) {
	assert(slots >= 1 && slots <= MAX_WORKERS)
	Each :: struct {
		task:  proc(data: rawptr, slot: int),
		data:  rawptr,
		slots: int,
	}
	e := Each{task, data, slots}
	every_lane(&e, proc(e: ^Each) {
		lane, _ := work.lane_here()
		if lane < e.slots do e.task(e.data, lane)
	})
}

// Runs task(data) on every lane at once, each as one lane of one: for jobs
// the lanes claim from a counter in data and run by themselves.
on_lanes_alone :: proc(task: proc(data: rawptr), data: rawptr) {
	Alone :: struct {
		task: proc(data: rawptr),
		data: rawptr,
	}
	a := Alone{task, data}
	every_lane(&a, proc(a: ^Alone) {
		work.lane_alone()
		a.task(a.data)
	})
}
