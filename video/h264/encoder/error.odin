package h264_encoder

// Refusals and resource failures are values; diagnostics are separate text.
Error :: enum {
	None,
	Invalid_Config,
	Invalid_Input,
	Invalid_State,
	Busy,
	First_Frame_Must_Be_IDR,
	Output_Required,
	Output_Owner_Mismatch,
	Borrowed_Output_Checkpoints,
	Picture_Capacity_Exhausted,
	Checkpoint_Capacity_Exhausted,
	Invalid_Checkpoint,
	Checkpoint_Config_Mismatch,
	Checkpoint_Output_Unavailable,
	Checkpoint_Reference_Overwritten,
	Checkpoint_Unavailable,
	Allocation_Failed,
	Stopped, // the stop flag of the job it ran in cut its work short
}

error_description :: proc(err: Error) -> string {
	switch err {
	case .None:
		return ""
	case .Invalid_Config:
		return "invalid encoder configuration"
	case .Invalid_Input:
		return "invalid input, source planes, work budget or edited frame index"
	case .Invalid_State:
		return "operation is invalid in the current encoder state"
	case .Busy:
		return "the encoder is already initialized or a frame is active"
	case .First_Frame_Must_Be_IDR:
		return "the first frame must be IDR"
	case .Output_Required:
		return "an output stream is required"
	case .Output_Owner_Mismatch:
		return "encoder output belongs to another stream or publication mode"
	case .Borrowed_Output_Checkpoints:
		return "borrowed lane output cannot retain or seek checkpoints"
	case .Picture_Capacity_Exhausted:
		return "all picture slots are retained"
	case .Checkpoint_Capacity_Exhausted:
		return "checkpoint capacity exhausted"
	case .Invalid_Checkpoint:
		return "invalid or released checkpoint"
	case .Checkpoint_Config_Mismatch:
		return "checkpoint configuration differs"
	case .Checkpoint_Output_Unavailable:
		return "checkpoint output prefix is unavailable"
	case .Checkpoint_Reference_Overwritten:
		return "checkpoint reference was overwritten"
	case .Checkpoint_Unavailable:
		return "no retained checkpoint precedes the edited frame"
	case .Allocation_Failed:
		return "encoder resource allocation failed"
	case .Stopped:
		return "the stop flag of the job the encoder ran in cut its work short"
	}
	return "unknown encoder error"
}
