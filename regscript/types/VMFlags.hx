package regscript.types;

// this isn't set in stone and may change in the future
// ps: by "change" i mean vm options may be co
// UHH MESSYY AAAA
enum abstract VMFlags(Int) to Int from Int {
    // wrong arg count throws instead of ignoring
	var STRICT_ARITY = 1 << 0;
	var NO_DEFAULT_GLOBALS = 1 << 1;
}
