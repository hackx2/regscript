package regscript.utils;

import haxe.extern.EitherType;

@:structInit @:publicFields
final class StackFrame {
	final name:String;
	final file:Null<String>;

	#if hscriptPos
	final line:Int;
	final col:Int;
	#end
}

@:nullSafety(Strict)
final class Error {
	public final msg:String;
	public final isStacktrace:Bool;
	public final fileName:Null<String>;
	public final frames:Array<StackFrame>;

	#if hscriptPos
	public final line:Int;
	public final col:Int;
	#end

	public function new(msg:EitherType<ErrorDef, String>, ?fileName:String, #if hscriptPos line:Int = 0, col:Int = 0, #end ?frames:Array<StackFrame>, isStacktrace:Bool = false) {
		this.isStacktrace = isStacktrace;
		
		this.msg = msg is ErrorDef ? errorToString(cast msg) : cast msg;
		this.fileName = fileName;
		this.frames = frames ?? [];

		#if hscriptPos
		this.line = line;
		this.col = col;
		#end
	}

	public static function errorToString(e:ErrorDef) {
		return switch e {
			case EInvalidAccess(name): 'Invalid access to field $name';
			case ENotAFunction(name): '$name is not a function';
		}
	}

	@:noCompletion
	inline function makeStacktrace() {
		final buf = new StringBuf();
		buf.add(msg);

		if (frames != null) for (i in frames) {
			/**
			<error msg>
				at <func name> (script.hx:621)
				at <func name> (script.hx:821)
			**/
			final file = i.file ?? fileName ?? '[script name not provided]';
			#if hscriptPos
			buf.add('\n\tat ${i.name} ($file:${i.line}:${i.col})');
			#else
			buf.add('\n\tat ${i.name} ($file)');
			#end
		}

		return buf.toString();
	}

	public function toString():String {
		if (isStacktrace) return makeStacktrace();
		
		final file = fileName ?? '<unknown>';
		#if hscriptPos
		return '$file:$line:$col: $msg';
		#else
		return '$file: $msg';
		#end
	}

	public inline static function rethrow(e:Dynamic):Void { // fine here?
		#if hl
		hl.Api.rethrow(e);
		#else
		throw e;
		#end
	}
}

enum ErrorDef {
	EInvalidAccess(name:String);
	ENotAFunction(name:String);
}