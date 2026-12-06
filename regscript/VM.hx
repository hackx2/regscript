package regscript;

import haxe.ds.Vector;
import haxe.ds.StringMap;
import haxe.extern.EitherType;

import regscript.utils.Tools;
import regscript.utils.Error;
import regscript.types.Instruction;

// based on luas register vm

@:nullSafety(Strict)
@:analyzer(user_var_fusion)
class VM {
	inline static final REGISTERS_START:Int = Config.MAX_CONSTS + Config.MAX_GLOBALS;
	inline static final TOTAL_SLOTS:Int = REGISTERS_START + Config.NUM_REGISTERS;

	/**
	 * Holds the slot position to the actual value.
	 * If for example you're looking for a float global
	 * it's slot number will be held here, and it's actual value
	 * will be held in `this.floats[slot]`
	 */
	var globals = new StringMap<Int>();

	var kinds = new Vector<ValueKind>(TOTAL_SLOTS);
	var floats = new Vector<Float>(TOTAL_SLOTS);
	var ints = new Vector<Int>(TOTAL_SLOTS);
	var objs = new Vector<Dynamic>(TOTAL_SLOTS);

	// ----

	var nextConstantSlot = 0;
	var nextGlobalSlot = Config.MAX_CONSTS;

	var currentClosure:Null<Closure> = null;
	var openUpvalues:Array<Upvalue> = [];

	var instructions:Vector<Int>;
	var constantsStart:Int = 0;
	var firstRegister:Int = 0;
	var pc:Int = 0;

	var callDepth:Int = 0;

	var savedFirstRegister:Vector<Null<Int>>;
	var savedPc:Vector<Null<Int>>;
	var savedResultSlot:Vector<Null<Int>>;
	var savedClosure:Vector<Null<Closure>>;

	public var fileName:String;

	public function new(fileName:String = "regscript.hx", ?globals:Map<String, Dynamic>) {
		this.fileName = fileName;

		this.instructions = new Vector<Int>(0);
		this.savedFirstRegister = new Vector<Int>(Config.MAX_CALL_DEPTH);
		this.savedPc = new Vector<Int>(Config.MAX_CALL_DEPTH);
		this.savedResultSlot = new Vector<Int>(Config.MAX_CALL_DEPTH);
		this.savedClosure = new Vector<Closure>(Config.MAX_CALL_DEPTH);

		// load da globals
		if(globals != null) for (n => v in globals) this._setGlobal(n, v);
	}

	/** Read a slot (duh) **/
	inline function readSlot(slot:Int):Dynamic {
		return switch kinds[slot] {
			case KIND_BOOL: ints[slot] != 0;
			case KIND_NULL: null;
			case KIND_FLOAT: floats[slot];
			case KIND_INT: ints[slot];
			case _: objs[slot];
		}
	}

	inline function writeSlot(slot:Int, val:Dynamic):Void {
		switch Type.typeof(val) {
			case TNull:
				_nullSlot(slot);
			case TInt:
				kinds[slot] = KIND_INT;
				ints[slot] = (val : Int);
			case TFloat:
				kinds[slot] = KIND_FLOAT;
				floats[slot] = (val : Float);
			case TBool:
				kinds[slot] = KIND_BOOL;
				ints[slot] = (val : Bool) ? 1 : 0;
			case _:
				kinds[slot] = KIND_OBJ;
				objs[slot] = val;
		}
	}

	inline function copySlot(to:Int, from:Int):Void {
		final kind = this.kinds[from]; this.kinds[to] = kind;
		this.ints[to] = this.ints[from];
		this.floats[to] = this.floats[from];
		this.objs[to] = this.objs[from];
	}

	inline function isTruthy(slot:Int):Bool {
		final kind:ValueKind = this.kinds[slot];
		return switch kind {
			case KIND_NULL: false;
			case KIND_BOOL: this.ints[slot] != 0;
			case _: true;
		}
	}

	/** can't find? create the slot then lol **/
	@:noCompletion inline function _findFallbackSlot(name:String):Int {
		var slot = this.globals.get(name);
		if(slot == null) {
			if(this.nextGlobalSlot >= REGISTERS_START) this.error("Too many globals");
			slot = this.nextGlobalSlot++;
			this.globals.set(name, slot);
		}
		return slot;
	}

	/** can't find? throw an error **/
	@:noCompletion inline function _findSlot(name:String):Int {
		final slot = this.globals.get(name);
		return (slot != null) ? slot : {
			this.error('Unknown identifier: ${name}');
			-1;
		};
	}

	var loadedProtos:Array<FunctionProto> = [];
	function loadConstants(fn:FunctionProto):FunctionProto {
		if (fn.constantsStart >= 0) return fn;
		if (this.nextConstantSlot + fn.constants.length > Config.MAX_CONSTS) this.error("Too many constants");

		fn.constantsStart = this.nextConstantSlot;
		loadedProtos.push(fn);
		this.nextConstantSlot += fn.constants.length;

		for (i in 0...fn.constants.length) {
			final v:Dynamic = fn.constants[i];
			this.writeSlot(fn.constantsStart + i, v);
			if (v is FunctionProto) {
				// recurse
				this.loadConstants((cast v : FunctionProto));
			}
		}

		return fn;
	}

	static inline function makeFrame(closure:Closure, pc:Int, file:String):StackFrame {
		final proto = closure.proto;
		final name = (proto.name != null && proto.name.length > 0) ? proto.name : 'anon';

		#if hscriptPos
		final pc = pc-1;

		final line = (pc >= 0 && pc < proto.lines.length) ? proto.lines[pc] : 0;
		final col = (pc >= 0 && pc < proto.cols.length) ? proto.cols[pc] : 0;

		return { name: name, file: file, line: line, col: col };
		#else
		return { name: name, file: file };
		#end
	}

	function captureFrames():Array<StackFrame> {
		final frames:Array<StackFrame> = [];

		for (i in 0...callDepth) {
			final closure:Null<Closure> = savedClosure[i];
			final pc:Null<Int> = savedPc[i];
			if (closure != null && pc != null) {
				frames.push(makeFrame(closure, pc, fileName));
			}
		}

		// current frame
		if (currentClosure != null) {
			frames.push(makeFrame(currentClosure, pc, fileName));
		}

		return frames;
	}

	/** Runtime error :3 **/
	public function error(msg:EitherType<ErrorDef, String>) {
		final frames = this.captureFrames();
		throw new Error(msg, fileName, #if hscriptPos 0,0, #end frames, true);
		return null; // stops null safety from complaining
	}

	/** Switches the current frame **/
	inline function switchFrame(closure:Closure, firstRegister:Int, pc:Int):Void {
		final func = closure.proto;
		this.currentClosure = closure;
		this.instructions = func.instructions;
		this.constantsStart = func.constantsStart;
		this.firstRegister = firstRegister;
		this.pc = pc;
	}

	inline function pushFrame(resSlot:Int):Void {
		final frame = this.callDepth++;
		this.savedClosure[frame] = this.currentClosure;
		this.savedFirstRegister[frame] = this.firstRegister;
		this.savedPc[frame] = this.pc;
		this.savedResultSlot[frame] = resSlot;
	}

	function popFrame(hasValue:Bool, registerSlot:Int):Void {
		final frame = --this.callDepth;
		final slot = this.savedResultSlot[frame];

		final closure = this.savedClosure[frame];
		final firstReg = this.savedFirstRegister[frame];
		final prevPc = this.savedPc[frame];

		if(slot != null) {
			if(hasValue) this.copySlot(slot, registerSlot);
			else this._nullSlot(slot);
		}
		if(closure != null && firstReg != null && prevPc != null) {
			this.switchFrame(closure, firstReg, prevPc);
		}

		this.savedClosure[frame] = null;
	}

	inline function storeUpvalue(uv:Upvalue, slot:Int):Void {
		uv.kind = kinds[slot];
		uv.int = ints[slot];
		uv.float = floats[slot];
		uv.obj = objs[slot];
	}

	inline function loadUpvalue(slot:Int, uv:Upvalue):Void {
		kinds[slot] = uv.kind;
		ints[slot] = uv.int;
		floats[slot] = uv.float;
		objs[slot] = uv.obj;
	}

	/**resolve or create an upvalue **/
	function captureUpvalue(slot:Int):Upvalue {
		var i = openUpvalues.length;
		while (i > 0 && openUpvalues[i - 1].slot > slot) i --;
		if(i > 0 && openUpvalues[i - 1].slot == slot) return openUpvalues[i -1];

		final uv = new Upvalue(slot);
		openUpvalues.insert(i, uv);
		return uv;
	}

	/**close all upvalues up until ``slot`**/
	function closeUpvalues(slot:Int) while (openUpvalues.length > 0) {
		final uv = openUpvalues[openUpvalues.length-1];
		if(uv.slot < slot) break;

		storeUpvalue(uv, uv.slot);

		uv.close();
		openUpvalues.pop();
	}

	inline function readUpvalue(slot:Int, uv:Upvalue):Void uv.state == OPEN ? copySlot(slot, uv.slot) : loadUpvalue(slot, uv);
	inline function writeUpvalue(uv:Upvalue, slot:Int):Void uv.state == OPEN ? copySlot(uv.slot, slot) : storeUpvalue(uv, slot);

	inline function _nullSlot(slot:Int):Void {
		kinds[slot] = KIND_NULL;
		ints[slot] = 0;
		floats[slot] = 0.0;
		objs[slot] = null;
	}

	inline function isEqual(slotL:Int, slotR:Int):Bool {
		final kindL = this.kinds[slotL];
		final kindR = this.kinds[slotR];

		if (kindL == kindR) {
			return switch kindL {
				case KIND_NULL: true;
				case KIND_BOOL, KIND_INT: this.ints[slotL] == this.ints[slotR];
				case KIND_FLOAT: this.floats[slotL] == this.floats[slotR];
				case KIND_OBJ: this.objs[slotL] == this.objs[slotR];
			};
		}

		return bothNumbers(slotL, slotR) && numFromSlot(slotL) == numFromSlot(slotR);
	}

	inline function isNumber(slot:Int):Bool {
		final k = this.kinds[slot];
		return k == KIND_INT || k == KIND_FLOAT;
	}

	inline function bothNumbers(l:Int, r:Int):Bool
		return isNumber(l) && isNumber(r);

	inline function bothInts(l:Int, r:Int):Bool
		return this.kinds[l] == KIND_INT && this.kinds[r] == KIND_INT;

	/** gets a number from the given num slot, returning it as a float **/
	inline function numFromSlot(slot:Int):Float
		return this.kinds[slot] == KIND_INT ? this.ints[slot] : this.floats[slot];

	inline function setInt(slot:Int, v:Int):Void {
		this.kinds[slot] = KIND_INT;
		this.ints[slot] = v;
	}

	inline function setFloat(slot:Int, v:Float):Void {
		this.kinds[slot] = KIND_FLOAT;
		this.floats[slot] = v;
	}

	inline function setBool(slot:Int, v:Bool):Void {
		this.kinds[slot] = KIND_BOOL;
		this.ints[slot] = v ? 1 : 0;
	}

	inline function slotOf(operand:Int):Int {
		final fco = Instruction.FIRST_CONST_OPERAND;
		return operand >= fco
			? this.constantsStart + operand - fco
			: this.firstRegister + operand;
	}
	/** Resolves slot of arg b**/
	inline function slotOfB(instruction:Int):Int return slotOf(Instruction.argumentB(instruction));
	/** Resolves slot of arg c **/
	inline function slotOfC(instruction:Int):Int return slotOf(Instruction.argumentC(instruction));

	// todo: cache more stuff

	var globalSlotCache = new Vector<Int>(Config.MAX_CONSTS, -1);
	/** @param create - whether a slot should be made if not found **/
	inline function globalSlotFor(constSlot:Int, create:Bool):Int {
		var _slot:Int = globalSlotCache[constSlot] ?? -1;
		if(_slot < 0) {
			final name:String = this.objs[constSlot];
			if(name == null) {
				this.error('missing global name at CONST slot $constSlot');
			}
			// fix njs complaining about blah blah cannot assign blah blah blah >:3
			@:nullSafety(Off) _slot = create ? _findFallbackSlot(name) : _findSlot(name);
			globalSlotCache[constSlot] = _slot;
		}
		return _slot;
	}


	/** for `div` and `mod`. if given arg is 0, throw :3**/
	inline function nonZero<T>(v:T):T { // generics :D
		if ((cast v : Float) == 0) this.error("division by zero");
		return v;
	}

	function binaryFallback(op:Op, slotA:Int, slotL:Int, slotR:Int):Void {
		final l = this.readSlot(slotL), r = this.readSlot(slotR);

		switch op {
			case ADD:
				this.writeSlot(slotA, Std.string(l) + Std.string(r));
				return;
			case _:
		}

		this.error('Cannot perform arithmetic on $l and $r');
	}

	function undoCallClosure(depth:Int, first:Int, oldClosure:Null<Closure>, oldFirst:Int, oldPc:Int):Void {
		this.closeUpvalues(first);
		while (this.callDepth > depth) this.savedClosure[--this.callDepth] = null;

		if (oldClosure != null) {
			this.switchFrame(oldClosure, oldFirst, oldPc);
		} else {
			this.currentClosure = null;
		}
	}

	inline function checkClosureCall(proto:FunctionProto, arity:Int, firstReg:Int):Void {
		// actually enforcing arity when calling a closure
		// oh wait, we should impl rest. y'know, the (...args) stuffs
		if (arity != proto.arity) {
			this.error('${proto.name} expects ${proto.arity} arg(s), got $arity');
		}

		if (this.callDepth >= Config.MAX_CALL_DEPTH || firstReg + proto.registersNeeded > TOTAL_SLOTS) {
			this.error("stack overflow");
		}
	}

	var nativeTop = 0;
	function callClosure(closure:Closure, args:Array<Dynamic>):Dynamic {
		final proto = closure.proto;
		this.loadConstants(proto);

		final base = this.currentClosure?.proto != null ? this.nativeTop : REGISTERS_START;
		final first = base + 1;

		this.checkClosureCall(proto, args.length, first);

		// func = reg x
		// reg x (x + 1 ... x+b)
		// b is basically the max argument thing
		for (i in 0...args.length) this.writeSlot(first + i, args[i]);

		final depth = this.callDepth;

		final oldClosure = this.currentClosure;
		final oldFirst = this.firstRegister;
		final oldPc = this.pc;
		final oldTop = this.nativeTop;

		var res:Dynamic = null;

		try {
			this.switchFrame(closure, first, 0);
			res = this.run(depth);
		} catch (e:Dynamic) {
			this.nativeTop = oldTop;
			this.undoCallClosure(depth, first, oldClosure, oldFirst, oldPc);
			Error.rethrow(e);
		}

		this.nativeTop = oldTop;
		this.undoCallClosure(depth, first, oldClosure, oldFirst, oldPc);

		return res;
	}

	function callValue(fn:Dynamic, args:Array<Dynamic>):Dynamic { // allow rest args?
		if(fn is Closure) return this.callClosure(cast fn, args);
		if(fn is FunctionProto) return this.callClosure(new Closure(cast fn, Tools.EMPTY_VEC()), args);
		if(Reflect.isFunction(fn)) return Reflect.callMethod(null, fn, args);

		this.error("cant call "+fn);

		return null;
	}

	// scary macro funcs below :3
	// not 100% on how macro functions work, but i think we can still use this class inside of a macro...
	// not too sure on why you'd even want to do such a thing... lol

	// 25.11.2026 - okay what if i combine all these arith macro funcs
	// into one single function with a few boolean toggles?
	// exactly how it was before but, y'know, more organized.
	macro static function arith(expr) return macro {
		final slotL = slotOfB(instruction);
		final slotR = slotOfC(instruction);

		if (bothInts(slotL, slotR)) {
			final l = ints[slotL];
			final r = ints[slotR];
			setInt(slotA, $expr);
		} else if (bothNumbers(slotL, slotR)) {
			final l = numFromSlot(slotL);
			final r = numFromSlot(slotR);
			setFloat(slotA, $expr);
		} else {
			binaryFallback(op, slotA, slotL, slotR);
		}
	}

	macro static function floatArith(expr) return macro {
		final slotL = slotOfB(instruction);
		final slotR = slotOfC(instruction);

		if (bothNumbers(slotL, slotR)) {
			final l = numFromSlot(slotL);
			final r = numFromSlot(slotR);
			setFloat(slotA, $expr);
		} else {
			binaryFallback(op, slotA, slotL, slotR);
		}
	}

	macro static function intArith(expr) return macro {
		final slotL = slotOfB(instruction);
		final slotR = slotOfC(instruction);

		if (bothInts(slotL, slotR)) {
			final l = ints[slotL];
			final r = ints[slotR];
			setInt(slotA, $expr);
		} else {
			binaryFallback(op, slotA, slotL, slotR);
		}
	}

	macro static function relationalOp(expr) return macro {
		final slotL = slotOfB(instruction);
		final slotR = slotOfC(instruction);

		if (bothNumbers(slotL, slotR)) {
			final l = numFromSlot(slotL);
			final r = numFromSlot(slotR);
			setBool(slotA, $expr);
		} else {
			binaryFallback(op, slotA, slotL, slotR);
		}
	}

	///

	inline function protectRegisters(topAlternative:Int = 0):Void {
		final proto = this.currentClosure?.proto;
		final reg = proto != null ? this.firstRegister + proto.registersNeeded : topAlternative;
		this.nativeTop = reg > topAlternative ? reg : topAlternative;
	}

	inline function getField(obj:Dynamic, field:String):Dynamic {
		if(obj == null) this.error(EInvalidAccess(field));
		return Reflect.getProperty(obj, field);
	}

	inline function setField(obj:Dynamic, field:String, value:Dynamic):Void {
		if(obj==null) this.error(EInvalidAccess(field));
		Reflect.setProperty(obj, field, value);
	}

	function callField(obj:Dynamic, field:String, args:Array<Dynamic>):Dynamic {
		if(obj==null) this.error(EInvalidAccess(field));

		final prop = Reflect.getProperty(obj, field);
		final func:Dynamic = this._toHaxe(prop);

		if(!Reflect.isFunction(func)) this.error(ENotAFunction(field));

		return Reflect.callMethod(obj, func, args);
	}

	function run(depth:Int):Dynamic {
		final kinds = this.kinds;
		final ints = this.ints;
		final floats = this.floats;
		final objs = this.objs;

		var pc = this.pc;
		inline function syncPc():Void this.pc = pc;
		var instructions = this.instructions;
		var constantsStart = this.constantsStart;
		var firstRegister = this.firstRegister;

		inline function refreshFrame():Void {
			pc = this.pc;
			instructions = this.instructions;
			constantsStart = this.constantsStart;
			firstRegister = this.firstRegister;
		}

		while (true) {
			final instruction = instructions[pc++];
			final op:Op = Instruction.opcodeOf(instruction);
			final slotA = firstRegister + Instruction.argumentA(instruction);

			switch op {
				case MOVE: // copy one slot to another
					final argB = Instruction.argumentB(instruction);
					this.copySlot(slotA, firstRegister + argB);

				case THROW:
					syncPc();
					throw this.readSlot(slotA);

				case LOAD_CONST:
					final argBig = Instruction.argumentBig(instruction);
					this.copySlot(slotA, constantsStart + argBig);

				case LOAD_BOOL: setBool(slotA, Instruction.argumentB(instruction) != 0);
				case LOAD_NULL: _nullSlot(slotA);

				case NEW_OBJECT: this.writeSlot(slotA, {});
				case NEW_CLOSURE:
					final argBig = Instruction.argumentBig(instruction);
					final proto:FunctionProto = objs[constantsStart+argBig];

					final upvalDescs = proto.upvalueDecs;
					final protoLength = upvalDescs.length;

					final upvals = new Vector<Upvalue>(protoLength);
					final closure = this.currentClosure;

					for(i in 0...protoLength) {
						final desc = upvalDescs[i];
						final parentSlot = desc.parentSlot;
						final slot = firstRegister+parentSlot;

						if(desc.fromParent) {
							upvals[i] = captureUpvalue(slot);
						} else {
							if(closure == null) {
								syncPc();
								this.error('parent closure needed for NEW_CLOSURE');
							} else {
								final parent = closure;
								upvals[i] = parent.upvalues[parentSlot];
							}
						}
					}

					this.writeSlot(slotA, new Closure(proto, upvals));

				case JUMP: pc += Instruction.argumentJump(instruction);
				case JUMP_IF_FALSE: if (!isTruthy(slotA)) pc += Instruction.argumentJump(instruction);
				case JUMP_IF_TRUE: if(isTruthy(slotA)) pc += Instruction.argumentJump(instruction);

				case GET_FIELD:
					syncPc();

					final slotB = slotOfB(instruction);
					final fieldName = objs[slotOfC(instruction)];

					this.protectRegisters();
					this.writeSlot(slotA, this.getField(this.readSlot(slotB), fieldName));
				case SET_FIELD:
					syncPc();

					final fieldName = objs[slotOfB(instruction)];
					final slotC = slotOfC(instruction);

					this.protectRegisters();
					this.setField(this.readSlot(slotA), fieldName, this._toHaxe(this.readSlot(slotC)));
				case CALL_FIELD:
					syncPc();

					final fieldName = objs[slotOfB(instruction)];
					final argC = Instruction.argumentC(instruction);

					this.protectRegisters(slotA + argC + 1);

					final obj = this.readSlot(slotA);
					final args:Array<Dynamic> = [for(i in 1...argC+1) this._toHaxe(this.readSlot(slotA + i))];
					this.writeSlot(slotA, this.callField(obj, fieldName, args));

				case GET_UPVALUE:
					syncPc();
					final closure = this.currentClosure;
					if (closure != null) {
						readUpvalue(slotA, (closure : Closure).upvalues[Instruction.argumentB(instruction)]);
					} else this.error('this.currentClosure is null');
				case SET_UPVALUE:
					syncPc();
					final closure = this.currentClosure;
					if (closure != null) {
						writeUpvalue(closure.upvalues[Instruction.argumentB(instruction)], slotA);
					} else this.error('currentClosure is null');
				case CLOSE_UPVALUES: closeUpvalues(slotA);

				// global stuff
				case GET_GLOBAL: copySlot(slotA, globalSlotFor(constantsStart + Instruction.argumentBig(instruction), false));
				case SET_GLOBAL: copySlot(globalSlotFor(constantsStart + Instruction.argumentBig(instruction), true), slotA);

				// arithmetic operations (USING MACROS :DDDDDDD)
				case ADD: syncPc();arith(l + r);
				case SUB: syncPc();arith(l - r);
				case MUL: syncPc();arith(l * r);
				case MOD: syncPc();arith(l % nonZero(r));
				case DIV: syncPc();floatArith(l / nonZero(r));
				case NEG: // -val
					final slotB = slotOfB(instruction);
					switch kinds[slotB] {
						case KIND_INT: setInt(slotA, -ints[slotB]);
						case KIND_FLOAT: setFloat(slotA, -floats[slotB]);
						case _:
							syncPc();
							this.error('Cannot negate ${readSlot(slotB)}');
					}

				// bitwise ops
				case BAND: syncPc();intArith(l & r);
				case BOR: syncPc();intArith(l | r);
				case BXOR: syncPc();intArith(l ^ r);
				case SHL: syncPc();intArith(l << r);
				case SHR: syncPc();intArith(l >> r);
				case USHR: syncPc();intArith(l >>> r);
				case BNOT:
					final slotB = slotOfB(instruction);
					if (kinds[slotB] == KIND_INT) setInt(slotA, ~ints[slotB]);
					else {
						syncPc();
						this.error('Cannot bitwise not ${readSlot(slotB)}');
					}

				// comparison ops
				case EQ:  setBool(slotA, isEqual(slotOfB(instruction), slotOfC(instruction)));
				case NEQ: setBool(slotA, !isEqual(slotOfB(instruction), slotOfC(instruction)));
				case NOT: setBool(slotA, !isTruthy(slotOfB(instruction)));
				case LT:  syncPc();relationalOp(l < r);
				case LTE: syncPc();relationalOp(l <= r);
				case GT:  syncPc();relationalOp(l > r);
				case GTE: syncPc();relationalOp(l >= r);

				case CALL:
					syncPc();
					final argB = Instruction.argumentB(instruction);
					final callee:Dynamic = (kinds[slotA] == KIND_OBJ) ? objs[slotA] : null;

					var closure:Null<Closure> = null;
					if(callee is Closure) {
						closure = cast callee;
					} else if(callee is FunctionProto) {
						closure = new Closure(cast callee, Tools.EMPTY_VEC());
					}

					if (closure != null) {
						final proto:FunctionProto = closure.proto;
						this.loadConstants(proto);
						final firstArgPos = slotA+1;
						this.checkClosureCall(proto, argB, firstArgPos);
						this.pushFrame(slotA);
						this.switchFrame(closure, firstArgPos, 0);

						refreshFrame();
					} else if (Reflect.isFunction(callee)) {
						final registersNeeded = currentClosure?.proto.registersNeeded;
						final argTop = slotA + argB + 1;

						if(registersNeeded != null) {
							final regTop = firstRegister + registersNeeded;
							nativeTop = regTop > argTop ? regTop : argTop;
						} else {
							nativeTop = argTop;
						}

						final args:Array<Dynamic> = [for (i in 1...argB + 1) this._toHaxe(this.readSlot(slotA + i))];
						this.writeSlot(slotA, Reflect.callMethod(null, callee, args));
					} else {
						this.error('Cannot call ${this.readSlot(slotA)}');
					}

				case RETURN:
					syncPc();
					final hasVal = Instruction.argumentB(instruction) != 0;
					this.closeUpvalues(firstRegister);
					if(callDepth == depth) return hasVal ? this.readSlot(slotA) : null;
					this.popFrame(hasVal, slotA);
					refreshFrame();

				case _:
					syncPc();
					this.error('unknown opcode ~ $op');
			}
		}
	}

	/** converts the given `v` into something YOU (not a vm) can use :3 **/
	inline function _toHaxe(v:Dynamic):Dynamic {
		if(v is FunctionProto) v = new Closure(cast v, Tools.EMPTY_VEC());
		if(v is Closure) {
			final c:Closure = cast v; // todo: make a proxy class
			return c.__cacheHostFunc ??= Reflect.makeVarArgs((args:Array<Dynamic>) -> {
				return this._toHaxe(this.callClosure(c,args));
			});
		}
		return v;
	}

	inline function _setGlobal(name:String, val:Dynamic):Void {
		this.writeSlot(this._findFallbackSlot(name), val);
		if (val is FunctionProto) this.loadConstants((cast val : FunctionProto));
	}

	inline function _getGlobal(name:String):Dynamic {
		return this.readSlot(this._findSlot(name));
	}

	// actual public api thing

	public function execute(main:FunctionProto):Dynamic { // copying hscript cuz (DUH)
		final main = new Closure(main, Tools.EMPTY_VEC());
		return this._toHaxe(this.callClosure(main, []));
	}

	/** call `name` with `?args` **/
	public function call(name:String, ?args:Array<Dynamic>):Dynamic {
		return this._toHaxe(this.callValue(this._getGlobal(name), args ?? []));
	}

	/** set `name` to `val` **/
	public function set(name:String, val:Dynamic):Void {
		this._setGlobal(name, val);
	}

	/** get `name` **/
	public function get(name:String):Dynamic { // `getGlobal` throws, while this doesn't...
		final slot = this.globals.get(name);
		return slot == null ? null : this._toHaxe(this.readSlot(slot));
	}

	/** returns with `name` exists within the globals table**/
	public function exists(name:String):Bool {
		return this.globals.exists(name);
	}

	/** Reset the vm (duh) **/
	public function reset() { // todo: test me
		for (i in 0...nextConstantSlot) {
			_nullSlot(i);
			// only reset used global slots
			globalSlotCache[i] = -1;
		}
		nextConstantSlot = 0;

		for (i in Config.MAX_CONSTS...nextGlobalSlot) _nullSlot(i);
		// js complains abt this for some reason
		@:nullSafety(Off) globals.clear();
		nextGlobalSlot = Config.MAX_CONSTS;

		final regLimit = nativeTop > REGISTERS_START ? nativeTop : REGISTERS_START;
		for(i in REGISTERS_START...regLimit) _nullSlot(i);

		for(i in openUpvalues) i.close();
		openUpvalues = [];

		for(i in 0...callDepth) {
			savedClosure[i] = null;
			savedFirstRegister[i] = null;
			savedPc[i] = null;
			savedResultSlot[i] = null;
		}

		for(p in loadedProtos) p.constantsStart = -1;
		loadedProtos = [];

		instructions = Tools.EMPTY_VEC();
		constantsStart = 0;
		firstRegister = 0;
		pc = 0;
		callDepth = 0;
		nativeTop = 0;
		currentClosure = null;
	}
}