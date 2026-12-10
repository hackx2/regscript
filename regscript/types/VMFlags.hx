package regscript.types;

// this isn't set in stone and may change in the future
// ps: by "change" i mean vm options may be co
 // UHH MESSYY AAAA
enum abstract VMFlags(Int) to Int from Int {
    var STRICT_ARITY = 1<<0; // wrong arg count throws instead of ignoring
    var ANOTHER_FLAG_IDK=1<<1;
    //public static var DEF = STRICT_ARITY; // uh idk
}

// abstract VMFlags(Int) from Int to Int {
    
// }