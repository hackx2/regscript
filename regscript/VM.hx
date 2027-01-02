package regscript;

import haxe.ds.Vector;
import haxe.ds.IntMap;
import haxe.ds.ObjectMap;
import haxe.ds.StringMap;
import haxe.Constraints.IMap;
import haxe.extern.EitherType;

import regscript.utils.Tools;
import regscript.utils.Error;
import regscript.types.VMFlags;
import regscript.types.Instruction;

// based on luas register vm

@:nullSafety(Strict)
@:analyzer(user_var_fusion)
class VM {
	inline static final REGISTERS_START:Int = Config.MAX_CONSTS + Config.MAX_GLOBALS;
	inline static final TOTAL_SLOTS:Int = REGISTERS_START + Config.NUM_REGISTERS;

	// ----

	// so, our VM uses parallel arrays(vectors) to avoid the overhead caused by dynamic boxing...
	// the `globals` string map contains the slot position of the given variable.
	// e.g., `globals.get('yo')` returns the slot position of value `yo`, which for this example is `22` (as var __slot)
	// then, we retrieve the the slot kind (the identifier which tells us WHAT SLOT GROUP(vectors) WE SHOULD LOOK IN TO FIND THE VALUE WE WANT).
	// this can be done by running `kinds[__slot (22)]`, for this example that will return KIND_BOOL (as var __kind).
	// now, since we now know the slot position and the kind, we just do ints[__slot] (bools are stored as ints ; however, may change in the future)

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
	var objs = new Vector<Dynamic>(TOTAL_SLOTS); // ? rename this to `dyns`?
	var upvals = new Vector<Null<Upvalue>>(TOTAL_SLOTS);

	// ----

	/** optional vm flags... defaults to Config.VM_FLAGS**/
	public var flags:VMFlags;
	public var fileName:String;

	var nextConstantSlot = 0;
	var nextGlobalSlot = Config.MAX_CONSTS;

	var currentClosure:Null<Closure> = null;

	var instructions:Vector<Int>;
	var constantsStart:Int = 0;
	var firstRegister:Int = 0;
	var pc:Int = 0;

	var callDepth:Int = 0;

	var savedFirstRegister:Vector<Int>;
	var savedPc:Vector<Int>;
	var savedResultSlot:Vector<Int>;
	var savedClosure:Vector<Null<Closure>>;

	var handlerTop:Int = 0;
	var handlers:Vector<Handler>;

	public function new(fileName:String = "regscript.hx", ?globals:Map<String, Dynamic>, ?flags:VMFlags) {
		this.fileName = fileName;
		this.flags = flags ?? Config.VM_FLAGS;

		this.instructions = Tools.EMPTY_VEC();
		this.savedFirstRegister = new Vector<Int>(Config.MAX_CALL_DEPTH);
		this.savedPc = new Vector<Int>(Config.MAX_CALL_DEPTH);
		this.savedResultSlot = new Vector<Int>(Config.MAX_CALL_DEPTH);
		this.savedClosure = new Vector<Null<Closure>>(Config.MAX_CALL_DEPTH);

		this.handlers = new Vector<Handler>(Config.MAX_CALL_DEPTH);
		for(i in 0...handlers.length) handlers[i] = new Handler();

		// Load default globals.
		if((this.flags & NO_DEFAULT_GLOBALS) == 0) this.loadDefaultGlobals();

		// load da globals
		if(globals != null) for (n => v in globals) this._setGlobal(n, v);
	}

	function loadDefaultGlobals():Void @:nullSafety(Off) {
		this._setGlobal("trace", Reflect.makeVarArgs((args:Array<Dynamic>) -> {
			var line = 0, method = "";

			final closure = this.currentClosure;
			if(closure != null) {
				final frame = makeFrame(closure, this.pc, this.fileName);
				method = frame.name;
				#if hscriptPos
				line = frame.line;
				#end
			}

			haxe.Log.trace(args.join(', '), { //todo
				fileName: this.fileName,
				lineNumber: line, // forcing this on me ig
				className: "",
				methodName: method
			});
			return null;
		}));
		this._setGlobal('Math', Math);
		this._setGlobal('Std', Std);
		this._setGlobal('StringTools', StringTools);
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
				clearSlot(slot);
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
		// Only write to `objs` when the slot actually holds an object...
		inline function _releaseObject(slot:Int):Void if(kinds[slot] == KIND_OBJ) {
			objs[slot] = null;
		}

		final kind = kinds[from];
		switch kind {
			case KIND_INT, KIND_BOOL: _releaseObject(to); ints[to] = ints[from];
			case KIND_FLOAT: _releaseObject(to); floats[to] = floats[from];
			case KIND_OBJ: objs[to] = objs[from];
			case _: _releaseObject(to);
		}
		kinds[to] = kind;
	}

	inline function clearSlot(slot:Int):Void {
		kinds[slot] = KIND_NULL;
		objs[slot] = null;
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

	var loadedProtos = new ObjectMap<FunctionProto, Bool>();
	@:nonVirtual function loadConstants(fn:FunctionProto):FunctionProto {
		if (fn.constantsStart >= 0 && loadedProtos.exists(fn)) return fn;
		if (this.nextConstantSlot + fn.constants.length > Config.MAX_CONSTS) this.error("Too many constants");

		fn.constantsStart = this.nextConstantSlot;
		loadedProtos.set(fn, true);
		this.nextConstantSlot += fn.constants.length;

		for (i in 0...fn.constants.length) {
			final v:Dynamic = fn.constants[i];
			this.writeSlot(fn.constantsStart + i, v);
			if (v is FunctionProto) this.loadConstants((cast v : FunctionProto));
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

	inline function popFrame(hasValue:Bool, registerSlot:Int):Void {
		final frame = --this.callDepth;
		final slot = this.savedResultSlot[frame];
		final closure = this.savedClosure[frame];

		if(hasValue) copySlot(slot, registerSlot);
		else clearSlot(slot);

		if(closure != null) {
			this.switchFrame(closure, this.savedFirstRegister[frame], this.savedPc[frame]);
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

	var upvalTop = 0;

	/**resolve or create an upvalue **/
	@:nonVirtual function captureUpvalue(slot:Int):Upvalue {
		var uv = upvals[slot];
		if(uv == null) {
			uv = new Upvalue(slot);
			if(slot >= upvalTop) upvalTop = slot+1;
			upvals[slot] = uv;
		}
		return uv;
	}

	/**close all upvalues up until ``slot`**/
	@:nonVirtual function closeUpvalues(slot:Int) {
		if(slot >= upvalTop) return;

		for(i in slot...upvalTop) {
			final uv = upvals[i];
			if(uv != null) {
				storeUpvalue(uv, i);
				uv.close();
				upvals[i] = null;
			}
		}

		upvalTop = slot;
	}

	inline function readUpvalue(slot:Int, uv:Upvalue):Void uv.state == OPEN ? copySlot(slot, uv.slot) : loadUpvalue(slot, uv);
	inline function writeUpvalue(uv:Upvalue, slot:Int):Void uv.state == OPEN ? copySlot(uv.slot, slot) : storeUpvalue(uv, slot);

	// todo: cache more stuff

	var globalSlotCache = new Vector<Int>(Config.MAX_CONSTS, -1);
	/** @param create - whether a slot should be made if not found **/
	inline function globalSlotFor(constSlot:Int, create:Bool):Int {
		var _slot:Int = globalSlotCache[constSlot];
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

	// ? do i get rid of macro methods to allow people to use the vm within the macro context?
	
	/** for `div` and `mod`. if given arg is 0, throw :3**/
	macro static function nonZero(v) return macro{
		final __v = $v;
		if(__v ==0) {
			syncPc();
			this.error("division by zero");
		}
		__v;
	}

	@:nonVirtual function binaryFallback(op:Op, slotA:Int, slotL:Int, slotR:Int):Void {
		final l:Dynamic = this.readSlot(slotL), r:Dynamic = this.readSlot(slotR);

		switch op {
			case ADD if(l is String || r is String):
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
		final registersNeeded = proto.registersNeeded;
		final needed = registersNeeded > arity ? registersNeeded:arity;

		if (this.callDepth >= Config.MAX_CALL_DEPTH || firstReg + needed > TOTAL_SLOTS) {
			this.error("stack overflow");
		}
	}

	// now arity is strictly enforced
	function fitArgs(proto:FunctionProto, args:Int, first:Int):Void/* if(proto.hasRest || args!=proto.arity) */{ // im stupid... i'll fix this later
		final strictFlags = (flags & VMFlags.STRICT_ARITY) != 0;
		final arity = proto.arity;

		var rest:Null<Array<Dynamic>> = null;
		if(proto.hasRest) {
			if(strictFlags && args < proto.minArity) {
				this.error('${proto.name} expects at least ${proto.minArity} arg(s), got $args');
			}

			rest = [for(i in arity...args) readSlot(first+i)];
		} else if (args != arity) {
			if(strictFlags && (args < proto.minArity || args > arity)) {
				final wants = proto.minArity == arity ? '$arity' : '${proto.minArity} to $arity';
				this.error('${proto.name} expects $wants arg(s), got $args');
			}
		}

		// set all ommited optionals to null (just clear the slot, bro)
		for(i in args...arity) clearSlot(first+i);

		if(rest != null) writeSlot(first+arity, rest);
	}

	var nativeTop = 0;
	@:nonVirtual function callClosure(closure:Closure, args:Array<Dynamic>):Dynamic {
		final proto = closure.proto;
		this.loadConstants(proto);

		final base = this.currentClosure?.proto != null ? this.nativeTop : REGISTERS_START;
		final first = base + 1;

		this.checkClosureCall(proto, args.length, first);

		// func = reg x
		// reg x (x + 1 ... x+b)
		// b is basically the max argument thing
		for (i in 0...args.length) this.writeSlot(first + i, args[i]);

		this.fitArgs(proto, args.length, first);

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
	macro static function binop(int, float, expr) {
		final skipInt = int.expr.match(EConst(CIdent("null")));
		final skipFloat = float.expr.match(EConst(CIdent("null")));

		var func = macro {
			syncPc();
			binaryFallback(op, slotA, slotL, slotR);
		};

		if(!skipFloat) func = macro if(bothNumbers(slotL, slotR)) {
			final l = numFromSlot(slotL);
			final r = numFromSlot(slotR);
			$float(slotA, $expr);
		} else $func;

		if(!skipInt) func = macro if(bothInts(slotL, slotR)) {
			final l =ints[slotL];
			final r = ints[slotR];
			$int(slotA, $expr);
		} else $func;

		return macro {
			final slotL = slotOfB(instruction);
			final slotR = slotOfC(instruction);
			$func;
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
		final func:Dynamic = this.toNative(prop);

		if(!Reflect.isFunction(func)) this.error(ENotAFunction(field));

		return Reflect.callMethod(obj, func, args);
	}

	function catchThrown(e:Dynamic):Void {
		final h = handlers[--handlerTop];

		closeUpvalues(h.slot);
		while(callDepth > h.depth) {
			savedClosure[--callDepth] = null;
		}

		final closure:Null<Closure> = h.closure;
		if(closure != null) {
			switchFrame(closure, h.first, h.pc);
		}

		writeSlot(h.slot, e);
	}

	function pushHandler(slot:Int, catchPc:Int):Void {
		if(handlerTop >= Config.MAX_CALL_DEPTH) {
			this.error('too many nested try/catch blocks');
		}

		final h = handlers[handlerTop++];
		h.closure = currentClosure;
		h.first = firstRegister;
		h.depth = callDepth;
		h.pc = catchPc;
		h.slot = slot;
	}

	// i wanna use #if REGION so baddd
	// QwQ
	// im lwk codename rotted

	function getIndex(obj:Dynamic, key:Dynamic):Dynamic {
		if(obj is Array) {
			if(!(key is Int)) this.error('Array index must be an Int, got $key');
			return (cast obj: Array<Dynamic>)[(key:Int)];
		}

		if(obj is IMap) return (cast obj : IMap<Dynamic, Dynamic>).get(key);

		this.error('Cannot index $obj');
		return null;
	}

	// i need to start explicitly typing everything.
	function setIndex(obj:Dynamic, key:Dynamic, value:Dynamic):Void {
		if(obj is Array) {
			if(!(key is Int)) this.error('Array index must be an Int, got $key');
			(cast obj: Array<Dynamic>)[(key:Int)] = value;
		} else if(obj is IMap) {
			(cast obj : IMap<Dynamic, Dynamic>).set(key, value);
		} else {
			this.error('Cannot index $obj');
		}
	}

	function run(depth:Int):Dynamic {
		final base = handlerTop;

		while (true) try {
			final res= dispatch(depth);
			handlerTop = base;
			return res;
		} catch(e:Dynamic) {
			if(handlerTop <= base) Error.rethrow(e); // again, is there event a point to this?
			catchThrown(e);
		}
	}

	// once finishing this vm we should start on writing the cpp-only JIT compiler
	// it'll only be for heavy maths blocks as i dont think JIT'ifying a hot-loop that uses reflect
	// would make a meaningful difference to performance PLUS it seems like a lot of work to implement
	// machine code-based reflect lookups. also, i think ima use sljit compiler -orbl
	function dispatch(depth:Int):Dynamic {
		final kinds = this.kinds;
		final ints = this.ints;
		final floats = this.floats;
		final objs = this.objs;

		var pc = this.pc;
		var instructions = this.instructions;
		var constantsStart = this.constantsStart;
		var firstRegister = this.firstRegister;

		inline function syncPc():Void this.pc = pc;

		inline function refreshFrame():Void {
			pc = this.pc;
			instructions = this.instructions;
			constantsStart = this.constantsStart;
			firstRegister = this.firstRegister;
		}

		inline function slotOf(operand:Int):Int {
			final fco = Instruction.FIRST_CONST_OPERAND;
			return operand >= fco
				? constantsStart + operand - fco
				: firstRegister + operand;
		}
		inline function slotOfB(instruction:Int):Int return slotOf(Instruction.argumentB(instruction));
		inline function slotOfC(instruction:Int):Int return slotOf(Instruction.argumentC(instruction));

		inline function isTruthy(slot:Int):Bool {
			final kind:ValueKind = kinds[slot];
			return switch kind {
				case KIND_NULL: false;
				case KIND_BOOL: ints[slot] != 0;
				case _: true;
			}
		}

		inline function isNumber(slot:Int):Bool {
			final k = kinds[slot];
			return k == KIND_INT || k == KIND_FLOAT;
		}

		inline function bothNumbers(l:Int, r:Int):Bool
			return isNumber(l) && isNumber(r);

		inline function bothInts(l:Int, r:Int):Bool
			return kinds[l] == KIND_INT && kinds[r] == KIND_INT;

		/** gets a number from the given num slot, returning it as a float **/
		inline function numFromSlot(slot:Int):Float
			return kinds[slot] == KIND_INT ? ints[slot] : floats[slot];

		inline function isEqual(slotL:Int, slotR:Int):Bool {
			final kindL = kinds[slotL];
			final kindR = kinds[slotR];

			if (kindL == kindR) {
				return switch kindL {
					case KIND_NULL: true;
					case KIND_BOOL, KIND_INT: ints[slotL] == ints[slotR];
					case KIND_FLOAT: floats[slotL] == floats[slotR];
					case KIND_OBJ: objs[slotL] == objs[slotR];
				};
			}

			return bothNumbers(slotL, slotR) && numFromSlot(slotL) == numFromSlot(slotR);
		}

		inline function setInt(slot:Int, v:Int):Void {
			kinds[slot] = KIND_INT;
			ints[slot] = v;
		}

		inline function setFloat(slot:Int, v:Float):Void {
			kinds[slot] = KIND_FLOAT;
			floats[slot] = v;
		}

		inline function setBool(slot:Int, v:Bool):Void {
			kinds[slot] = KIND_BOOL;
			ints[slot] = v ? 1 : 0;
		}

		inline function setObj(slot:Int, v:Dynamic):Void {
			kinds[slot] = KIND_OBJ;
			objs[slot] = v;
		}

		while (true) {
			final instruction = instructions[pc++];
			final op:Op = Instruction.opcodeOf(instruction);
			final slotA = firstRegister + Instruction.argumentA(instruction);

			switch op {
				case MOVE: // copy one slot to another
					final argB = Instruction.argumentB(instruction);
					copySlot(slotA, firstRegister + argB);

				case THROW:
					syncPc();
					throw this.readSlot(slotA);

				case LOAD_CONST:
					final argBig = Instruction.argumentBig(instruction);
					copySlot(slotA, constantsStart + argBig);

				case LOAD_BOOL: setBool(slotA, Instruction.argumentB(instruction) != 0);
				case LOAD_NULL: clearSlot(slotA);

				// where do i put this
				case ARRAY_PUSH: { // just ignore me bro
					(objs[slotA] : Array<Dynamic>).push(this.toNative(this.readSlot(slotOfB(instruction))));
				}

				case TRY_BEGIN:
					syncPc();
					this.pushHandler(slotA, pc + Instruction.argumentJump(instruction));
				case TRY_END: handlerTop--;

				case NEW_INSTANCE:
					syncPc();
					final argB = Instruction.argumentB(instruction);
					this.protectRegisters(slotA+argB+1);

					final cls:Dynamic = this.readSlot(slotA);
					if(cls == null) {
						this.error('Cannot instantiate null :CCCCCC');
					}

					final args:Array<Dynamic> = [for(i in 1...argB + 1) this.toNative(this.readSlot(slotA+i))];
					this.writeSlot(slotA, Type.createInstance(cls, args));

				case NEW_MAP:
					final map:Dynamic = switch (Instruction.argumentB(instruction):MapKind) {
						case STRING_KEYS: new StringMap<Dynamic>();
						case INT_KEYS: new IntMap<Dynamic>();
						case _: new ObjectMap<Dynamic, Dynamic>();
					}
					setObj(slotA, map);
				case NEW_ARRAY: setObj(slotA, ([]: Array<Dynamic>));
				case NEW_OBJECT: setObj(slotA, {});
				case NEW_CLOSURE:
					final argBig = Instruction.argumentBig(instruction);
					final proto:FunctionProto = objs[constantsStart+argBig];

					final upvalDescs = proto.upvalueDecs;
					final protoLength = upvalDescs.length;

					final upvals = new Vector<Upvalue>(protoLength);
					final closure = this.currentClosure;

					for(i in 0...protoLength) {
						final desc:UpvalueDesc = upvalDescs[i];
						final parentSlot:Int = desc.parentSlot;

						if (desc.fromParent) {
							final slot:Int = firstRegister + parentSlot;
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

					setObj(slotA, new Closure(proto, upvals));

				case JUMP: pc += Instruction.argumentJump(instruction);
				case JUMP_IF_FALSE: if (!isTruthy(slotA)) pc += Instruction.argumentJump(instruction);
				case JUMP_IF_TRUE: if(isTruthy(slotA)) pc += Instruction.argumentJump(instruction);

				case GET_INDEX:
					syncPc();
					final obj = this.readSlot(slotOfB(instruction));
					this.writeSlot(slotA, this.getIndex(obj, this.readSlot(slotOfC(instruction))));
				case SET_INDEX:
					syncPc();
					final key = this.readSlot(slotOfB(instruction));
					this.setIndex(this.readSlot(slotA), key, this.toNative(this.readSlot(slotOfC(instruction))));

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
					this.setField(this.readSlot(slotA), fieldName, this.toNative(this.readSlot(slotC)));
				case CALL_FIELD:
					syncPc();

					final fieldName = objs[slotOfB(instruction)];
					final argC = Instruction.argumentC(instruction);

					this.protectRegisters(slotA + argC + 1);

					final obj = this.readSlot(slotA);
					final args:Array<Dynamic> = [for(i in 1...argC+1) this.toNative(this.readSlot(slotA + i))];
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
				case GET_GLOBAL: 
					final c = constantsStart + Instruction.argumentBig(instruction);
					if(globalSlotCache[c] < 0) syncPc();
					copySlot(slotA, globalSlotFor(c, false));
				case SET_GLOBAL: 
					final c = constantsStart + Instruction.argumentBig(instruction);
					if(globalSlotCache[c] < 0) syncPc();
					copySlot(globalSlotFor(c, true), slotA);

				// arithmetic operations (USING MACROS :DDDDDDD)
				case ADD: binop(setInt, setFloat, l + r);
				case SUB: binop(setInt, setFloat, l - r);
				case MUL: binop(setInt, setFloat, l * r);
				case MOD: binop(setInt, setFloat, l % nonZero(r));
				case DIV: binop(null, setFloat, l / nonZero(r));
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
				case BAND: binop(setInt, null, l & r);
				case BOR: binop(setInt, null, l | r);
				case BXOR: binop(setInt, null, l ^ r);
				case SHL: binop(setInt, null, l << r);
				case SHR: binop(setInt, null, l >> r);
				case USHR: binop(setInt, null, l >>> r);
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
				case LT:  binop(setBool, setBool, l < r);
				case LTE: binop(setBool, setBool, l <= r);
				case GT:  binop(setBool, setBool, l > r);
				case GTE: binop(setBool, setBool, l >= r);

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
						this.fitArgs(proto, argB, firstArgPos);
						this.pushFrame(slotA);
						this.switchFrame(closure, firstArgPos, 0);

						refreshFrame();
					} else if (Reflect.isFunction(callee)) {
						this.protectRegisters(slotA + argB + 1);

						final args:Array<Dynamic> = [for (i in 1...argB + 1) this.toNative(this.readSlot(slotA + i))];
						this.writeSlot(slotA, Reflect.callMethod(null, callee, args));
					} else {
						this.error('Cannot call ${this.readSlot(slotA)}');
					}

				case RETURN:
					syncPc();
					final hasVal = Instruction.argumentB(instruction) != 0;
					this.closeUpvalues(firstRegister);

					while(handlerTop > 0 && handlers[handlerTop-1].first >= firstRegister) {
						handlerTop--;
					}

					if(callDepth == depth) {
						return hasVal ? this.readSlot(slotA) : null;
					}

					this.popFrame(hasVal, slotA);
					refreshFrame();

				case _:
					syncPc();
					this.error('unknown opcode ~ $op');
			}
		}
	}

	/** converts the given `v` into something YOU (not a vm) can use :3 **/
	inline function toNative(v:Dynamic):Dynamic {
		if(v is FunctionProto) v = new Closure(cast v, Tools.EMPTY_VEC());
		if(v is Closure) {
			final c:Closure = cast v; // todo: make a proxy class
			return c.__func ??= Reflect.makeVarArgs((args:Array<Dynamic>) -> {
				return this.toNative(this.callClosure(c,args));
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
		return this.toNative(this.callClosure(main, []));
	}

	/** call `name` with `?args` **/
	public function call(name:String, ?args:Array<Dynamic>):Dynamic {
		return this.toNative(this.callValue(this._getGlobal(name), args ?? []));
	}

	/** set `name` to `val` **/
	public function set(name:String, val:Dynamic):Void {
		this._setGlobal(name, val);
	}

	/** get `name` **/
	public function get(name:String):Dynamic { // `getGlobal` throws, while this doesn't...
		final slot = this.globals.get(name);
		return slot == null ? null : this.toNative(this.readSlot(slot));
	}

	/** returns with `name` exists within the globals table**/
	public function exists(name:String):Bool {
		return this.globals.exists(name);
	}

	/** Reset the vm (duh) **/
	public function reset():Void {
		for (i in 0...nextConstantSlot) {
			clearSlot(i);
			// only reset used global slots
			globalSlotCache[i] = -1;
		}
		nextConstantSlot = 0;

		for (i in Config.MAX_CONSTS...nextGlobalSlot) clearSlot(i);
		// js complains abt this for some reason
		#if js @:nullSafety(Off) #end globals.clear();
		nextGlobalSlot = Config.MAX_CONSTS;

		final regLimit = nativeTop > REGISTERS_START ? nativeTop : REGISTERS_START;
		for(i in REGISTERS_START...regLimit) clearSlot(i);

		// reset upvalues
		for(i in REGISTERS_START...TOTAL_SLOTS) {
			final uv = upvals[i];
			if(uv != null) {
				uv.close();
				upvals[i] = null;
			}
		}

		for(h in handlers) h.closure = null;
		for(i in 0...callDepth) savedClosure[i] = null;

		for(p in loadedProtos.keys()) p.constantsStart = -1;
		loadedProtos = new ObjectMap<FunctionProto, Bool>();

		instructions = Tools.EMPTY_VEC();
		constantsStart = 0;
		firstRegister = 0;
		pc = 0;
		callDepth = 0;
		nativeTop = 0;
		handlerTop = 0;
		currentClosure = null;
	}

	var __disposed:Bool = false;
	public function dispose():Void {
		if(__disposed) return;

		this.reset(); // pointless?
		__disposed = true;

		kinds = Tools.EMPTY_VEC();
		ints = Tools.EMPTY_VEC();
		floats = Tools.EMPTY_VEC();
		objs = Tools.EMPTY_VEC();
		upvals = Tools.EMPTY_VEC();
		handlers = Tools.EMPTY_VEC();
		globalSlotCache = Tools.EMPTY_VEC();
		savedFirstRegister = Tools.EMPTY_VEC();
		savedPc = Tools.EMPTY_VEC();
		savedResultSlot = Tools.EMPTY_VEC();
		savedClosure = Tools.EMPTY_VEC();
	}
}

@:publicFields
private class Handler {
	var depth:Int = 0;
	var pc:Int = 0;
	var slot:Int = 0;
	var first:Int = 0;
	var closure:Null<Closure> = null;
	function new() {}
}