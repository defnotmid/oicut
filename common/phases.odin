package common

import work "deps:oplat/work"

// Parallel phases on the caller's lanes (oplat:work). oicut starts no
// threads and takes no pool: a call that does parallel work is made by every
// lane of the caller's lane program, with lane 0's arguments the ones that
// count. Lane 0 runs the call, and at each parallel phase (lanes_run) hands
// the other lanes the phase's task; they run it with lane 0 and wait for the
// next. Only lane 0's results mean anything: the other lanes return zero
// values. On a thread that is no lane, or with one lane, the call runs alone.
//
// Every lane reaches the same sync points whatever lane 0 finds (an error, a
// stop), since the other lanes branch only on what lane 0 broadcasts.

@(private = "file")
Phase :: struct {
	task:  proc(data: rawptr), // nil: the call is over
	data:  rawptr,
	count: int, // lanes that run it
}

// Lane 0: the lane-aware calls it is inside.
@(private = "file", thread_local)
phase_depth: int
// This thread is inside a phase's task, where nested phases run alone.
@(private = "file", thread_local)
phase_task: bool

// First in a call that reaches lanes_run: `if lanes_enter() do return`, then
// `defer lanes_leave()`. On lane 0, and on a thread that is no lane, it
// returns false at once. On the other lanes it runs the phases lane 0 hands
// out until lane 0 leaves the call, then returns true.
lanes_enter :: proc() -> (follower: bool) {
	lane, lanes := work.lane_here()
	if lanes == 1 || phase_task do return false
	if lane == 0 {
		phase_depth += 1
		return false
	}
	for {
		p: Phase
		work.lane_broadcast(&p)
		if p.task == nil do return true
		if lane < p.count {
			phase_task = true
			p.task(p.data)
			phase_task = false
		}
		work.lane_sync()
	}
}

lanes_leave :: proc() {
	_, lanes := work.lane_here()
	if lanes == 1 || phase_task do return
	phase_depth -= 1
	if phase_depth == 0 {
		p: Phase
		work.lane_broadcast(&p)
	}
}

// Runs task(data) on min(count, lanes) lanes at once and returns when all
// have. The task claims its units from a counter in data. It runs alone on
// the caller when count is 1, on a thread that is no lane, inside another
// phase's task, and outside a lanes_enter call.
lanes_run :: proc(count: int, task: proc(data: rawptr), data: rawptr) {
	_, lanes := work.lane_here()
	if lanes == 1 || count <= 1 || phase_task || phase_depth == 0 {
		task(data)
		return
	}
	p := Phase{task, data, count}
	work.lane_broadcast(&p)
	phase_task = true
	task(data)
	phase_task = false
	work.lane_sync()
}

// Runs body(data) on the calling thread with `lanes` lanes for the phases of
// the oicut calls it makes, and returns when it has: for a program or a test
// that is no lane program. `stop`, if given, is what work.stopped() reads.
run_on_lanes :: proc(lanes: int, body: proc(data: rawptr), data: rawptr, stop: ^bool = nil) {
	Call :: struct {
		body: proc(data: rawptr),
		data: rawptr,
	}
	c := Call{body, data}
	work.run_lanes(lanes, proc(p: rawptr) {
		if lanes_enter() do return
		defer lanes_leave()
		c := (^Call)(p)
		c.body(c.data)
	}, &c, stop)
}
