package regscript;

import regscript.types.VMFlags;

final class Config {
	public inline static final MAX_CONSTS = 1 << 15;
	public inline static final MAX_GLOBALS = 1 << 11;
	public inline static final NUM_REGISTERS = 1 << 16;
	public inline static final MAX_CALL_DEPTH = 2048;

	/** default vm flags :3 **/
	public static inline var VM_FLAGS:VMFlags = STRICT_ARITY | ANOTHER_FLAG_IDK;
}
